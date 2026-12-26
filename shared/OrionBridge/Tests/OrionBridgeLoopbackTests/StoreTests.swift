#if os(macOS)
import Foundation
import Synchronization
import Testing
import OrionBridge
@testable import OrionBridgeLoopback

/// Stands in for the socket and the server. Nothing here opens a port.
private final class FakeSocket: LoopbackSocket {
    struct Broken: Error {}
    private struct State { var replies: [String]; var sent: [String] = []; var cancelled = false }
    private let state: Mutex<State>
    private let opens: Bool

    init(opens: Bool = true, replies: [String] = []) {
        self.opens = opens
        state = Mutex(State(replies: [#"{"type":"connection_ack","status":"connected"}"#] + replies))
    }

    var sent: [String] { state.withLock { $0.sent } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }
    func status() async throws -> Data {
        Data(#"{"status":"ready","memory_only":\#(opens),"processing_mode":"split"}"#.utf8)
    }
    func start() {}
    func write(_ text: String) async throws { state.withLock { $0.sent.append(text) } }
    func cancel() { state.withLock { $0.cancelled = true } }

    /// Waits for a reply that may never come, the way a stuck server would.
    func read() async throws -> Data {
        while true {
            let next: String? = try state.withLock {
                guard !$0.cancelled else { throw Broken() }
                return $0.replies.isEmpty ? nil : $0.replies.removeFirst()
            }
            if let next { return Data(next.utf8) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// Hands out the given sockets in order and counts each attempt to connect.
private final class Dialer: Sendable {
    private let sockets: [FakeSocket]
    private let used = Mutex(0)
    var count: Int { used.withLock { $0 } }
    init(_ sockets: FakeSocket...) { self.sockets = sockets }

    func store(deadline: Duration = .seconds(5)) throws -> LoopbackEvidenceStore {
        try LoopbackEvidenceStore(port: 1024, deadline: deadline) { [self] _ in
            used.withLock { index in
                defer { index += 1 }
                return sockets[index]
            }
        }
    }
}

struct StoreTests {
    let forgotten = #"{"type":"memory_forgotten","deleted":2}"#

    @Test(arguments: [0, 80, 1023] as [UInt16]) func `privileged ports are refused`(port: UInt16) {
        #expect(throws: LoopbackEvidenceStore.Failure.invalidPort) { try LoopbackEvidenceStore(port: port) }
    }

    @Test func `forget is sent once with this pair's name only`() async throws {
        // Today's server ignores fields it does not know, so the adapter must not send an erasure's ID or
        // cutoff until the server says it supports them.
        let socket = FakeSocket(replies: [forgotten, forgotten])
        let store = try Dialer(socket).store()
        #expect(try await store.forget(history: "pair-a") == 2)
        #expect(try await store.forget(Erasure(id: UUID(), cutoff: 5), history: "pair-a") == 2)
        #expect(socket.sent.count == 2)
        for sent in socket.sent {
            let packet = try #require(try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: String])
            #expect(packet == ["type": "forget_memory", "device_id": "pair-a"])
        }
    }

    /// The saved connection dies and something else could own the port. The second socket must stay unused.
    @Test func `a lost connection never leads to a second one`() async throws {
        let (first, other) = (FakeSocket(replies: [forgotten]), FakeSocket(replies: [forgotten]))
        let dialer = Dialer(first, other)
        let store = try dialer.store(deadline: .milliseconds(200))
        #expect(try await store.forget(history: "a") == 2)
        first.cancel()
        await #expect(throws: FakeSocket.Broken.self) { try await store.forget(history: "a") }
        #expect(await store.isClosed)
        let frame = try Observation(id: UUID(), capturedAt: 5, objects: [])
        await #expect(throws: LoopbackEvidenceStore.Failure.closed) { try await store.forget(history: "a") }
        await #expect(throws: LoopbackEvidenceStore.Failure.closed) { try await store.record(frame, history: "a") }
        await #expect(throws: LoopbackEvidenceStore.Failure.closed) {
            try await store.answer(Question("Where is the cup?"), history: "a")
        }
        #expect(dialer.count == 1)
        #expect(other.sent.isEmpty)
    }

    @Test func `a stuck or confused server closes the store`() async throws {
        for replies in [[], [#"{"type":"frame_processed","frame_id":"x"}"#], ["not json"]] {
            let socket = FakeSocket(replies: replies)
            let dialer = Dialer(socket, FakeSocket())
            let store = try dialer.store(deadline: .milliseconds(50))
            await #expect(throws: (any Error).self) { try await store.forget(history: "a") }
            #expect(await store.isClosed)
            #expect(socket.isCancelled)
            await #expect(throws: LoopbackEvidenceStore.Failure.closed) { try await store.forget(history: "a") }
            #expect(dialer.count == 1)
        }
    }

    @Test func `closing stops a waiting forget and every later call`() async throws {
        let dialer = Dialer(FakeSocket(), FakeSocket(replies: [forgotten]))
        let store = try dialer.store()
        let waiting = Task { try await store.forget(history: "a") }
        while dialer.count == 0 { await Task.yield() }
        await store.close()
        await #expect(throws: (any Error).self) { try await waiting.value }
        await #expect(throws: LoopbackEvidenceStore.Failure.closed) { try await store.forget(history: "a") }
        #expect(dialer.count == 1)

        let unused = Dialer()
        let never = try unused.store()
        await never.close()
        await #expect(throws: LoopbackEvidenceStore.Failure.closed) { try await never.forget(history: "a") }
        #expect(unused.count == 0)
    }

    @Test func `a server with the wrong profile receives nothing`() async throws {
        let (wrong, right) = (FakeSocket(opens: false), FakeSocket(replies: [forgotten]))
        let store = try Dialer(wrong, right).store()
        await #expect(throws: LoopbackEvidenceStore.Failure.wrongProfile) { try await store.forget(history: "a") }
        #expect(wrong.sent.isEmpty && wrong.isCancelled)
        // No connection was ever made, so the owner may start the right server and try again.
        #expect(try await store.forget(history: "a") == 2)
    }

    /// Both replies to a frame must name it. A late reply to an earlier frame would confirm the wrong one.
    @Test(arguments: ["none", "update", "done", "error"]) func `a reply about another frame never counts`(wrong: String) async throws {
        let frame = try Observation(id: UUID(), capturedAt: 5, objects: [])
        let (id, other) = (frame.id.uuidString, UUID().uuidString)
        let failure = wrong == "error" ? #","error":"failed""# : ""
        let socket = FakeSocket(replies: [
            #"{"type":"live_update","frame_id":"\#(wrong == "update" ? other : id)"\#(failure)}"#,
            #"{"type":"frame_processed","frame_id":"\#(wrong == "done" ? other : id)"}"#
        ])
        let store = try Dialer(socket).store()
        if wrong == "none" {
            try await store.record(frame, history: "a")
        } else {
            await #expect(throws: LoopbackEvidenceStore.Failure.unexpectedReply) { try await store.record(frame, history: "a") }
        }
        #expect(await store.isClosed == (wrong != "none"))
    }

    @Test func `a refused packet keeps the connection`() async throws {
        let dialer = Dialer(FakeSocket(replies: [#"{"type":"error","message":"Invalid"}"#, forgotten]))
        let store = try dialer.store()
        await #expect(throws: BridgeFault.invalid) { try await store.record(Observation(id: UUID(), capturedAt: 5, objects: []), history: "a") }
        #expect(try await store.forget(history: "a") == 2)
        #expect(dialer.count == 1)
    }
}
#endif
