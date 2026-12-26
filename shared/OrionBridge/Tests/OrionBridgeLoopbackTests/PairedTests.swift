#if os(macOS)
import Foundation
import Synchronization
import Testing
@testable import OrionBridge
@testable import OrionBridgeLoopback

private typealias Failure = LoopbackEvidenceStore.Failure
private typealias JSON = [String: Any]

private func encoded(_ value: JSON) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)
}

private func offer(_ instance: UUID, version: Int = 1) -> String {
    #","paired_store":{"version":\#(version),"instance_id":"\#(instance.uuidString.lowercased())"}"#
}

/// One in-memory connection. `respond` returns the messages for each packet. Nothing here opens a port.
private final class ScriptedSocket: LoopbackSocket {
    struct Broken: Error {}
    private struct State { var replies: [String] = []; var sent: [String] = []; var started = false; var cancelled = false }
    private let state = Mutex(State())
    private let profile: String
    private let statusOffer: String
    private let acknowledgement: String
    private let statusDelay: Duration
    private let respond: @Sendable (JSON) -> [String]

    static let split = #""status":"ready","memory_only":true,"processing_mode":"split""#

    init(profile: String = split, status: String = "", acknowledgement: String = "", statusDelay: Duration = .zero,
         respond: @escaping @Sendable (JSON) -> [String] = { _ in [] }) {
        self.profile = profile
        statusOffer = status
        self.acknowledgement = #"{"type":"connection_ack","status":"connected"\#(acknowledgement)}"#
        self.statusDelay = statusDelay
        self.respond = respond
    }

    convenience init(_ instance: UUID, statusDelay: Duration = .zero,
                     respond: @escaping @Sendable (JSON) -> [String] = { _ in [] }) {
        self.init(status: offer(instance), acknowledgement: offer(instance), statusDelay: statusDelay, respond: respond)
    }

    var sent: [JSON] {
        state.withLock { $0.sent }.map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! JSON }
    }
    var isStarted: Bool { state.withLock { $0.started } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }

    func status() async throws -> Data {
        try await Task.sleep(for: statusDelay)
        return Data("{\(profile)\(statusOffer)}".utf8)
    }
    func start() { state.withLock { $0.started = true; $0.replies = [acknowledgement] } }
    func cancel() { state.withLock { $0.cancelled = true } }
    func write(_ text: String) async throws {
        try state.withLock { if $0.cancelled { throw Broken() }; $0.sent.append(text) }
        let replies = respond(try JSONSerialization.jsonObject(with: Data(text.utf8)) as! JSON)
        state.withLock { $0.replies += replies }
    }
    /// A reply that `respond` held back.
    func deliver(_ reply: JSON) { state.withLock { $0.replies.append(encoded(reply)) } }
    func read() async throws -> Data {
        while true {
            let next: String? = try state.withLock {
                guard !$0.cancelled else { throw Broken() }
                return $0.replies.isEmpty ? nil : $0.replies.removeFirst()
            }
            if let next { return Data(next.utf8) }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// The rules in handoffs/store.md, for one pair, shared by every connection to one server instance.
private final class PairedServer: Sendable {
    struct State {
        var rows: [String: Double] = [:]
        var receipts: [String: (cutoff: Double, deleted: Int)] = [:]
        var cutoff = -Double.infinity
        var losesNextForgetReply = false
        var refusals: [String] = []
    }
    let instance = UUID()
    let state = Mutex(State())

    func socket() -> ScriptedSocket { ScriptedSocket(instance) { [self] in reply(to: $0) } }

    private func reply(to packet: JSON) -> [String] {
        let id = packet["request_id"] as! String
        func refuse(_ code: String) -> [String] {
            state.withLock { $0.refusals.append(code) }
            return [encoded(["type": "paired_error", "request_id": id, "code": code])]
        }
        guard packet["instance_id"] as? String == instance.uuidString.lowercased() else { return refuse("instance") }
        switch packet["type"] as? String {
        case "paired_record":
            let time = packet["timestamp"] as! Double
            guard time > state.withLock({ $0.cutoff }) else { return refuse("stale") }
            state.withLock { $0.rows[id] = time }
            return [encoded(["type": "paired_recorded", "request_id": id])]
        case "paired_forget":
            let cutoff = packet["cutoff"] as! Double
            let (deleted, silent) = state.withLock { state in
                if state.receipts[id] == nil {
                    state.receipts[id] = (cutoff, state.rows.count)
                    state.cutoff = max(state.cutoff, cutoff, state.rows.values.max() ?? cutoff)
                    state.rows = [:]
                }
                defer { state.losesNextForgetReply = false }
                return (state.receipts[id]!.deleted, state.losesNextForgetReply)
            }
            return silent ? [] : [encoded(["type": "paired_forgotten", "request_id": id, "deleted": deleted])]
        default: return refuse("invalid")
        }
    }
}

struct PairedTests {
    private let instance = UUID()
    private let frame = try! Observation(id: UUID(), capturedAt: 1_700_000_000.125, objects: [
        ObservedObject(label: "cup", confidence: 0.5, box: NormalizedBox([0.25, 0.25, 0.5, 0.5]))
    ])
    private let erasure = Erasure(id: UUID(), cutoff: 1_700_000_001.0625)

    private func store(_ sockets: ScriptedSocket..., instance: UUID? = nil, deadline: Duration = .seconds(4)) throws
        -> (LoopbackEvidenceStore, dials: @Sendable () -> Int) {
        let count = Counter()
        let store = try LoopbackEvidenceStore(port: 1024, instance: instance ?? self.instance, deadline: deadline) { _ in
            sockets[count.next()]
        }
        return (store, { count.value })
    }

    private final class Counter: Sendable {
        private let state = Mutex(0)
        var value: Int { state.withLock { $0 } }
        func next() -> Int { state.withLock { defer { $0 += 1 }; return $0 } }
    }

    @Test func `each call sends the agreed fields and reads the matching reply`() async throws {
        let seen = frame.id.uuidString.lowercased()
        let socket = ScriptedSocket(instance) { packet in
            let id = packet["request_id"]!
            switch packet["type"] as! String {
            case "paired_record": return [encoded(["type": "paired_recorded", "request_id": id])]
            case "paired_forget": return [encoded(["type": "paired_forgotten", "request_id": id, "deleted": 3])]
            default:
                let hit: JSON = ["frame_id": seen, "timestamp": 1_700_000_000.125, "label": "cup", "confidence": 0.5,
                                 "bbox": [0.25, 0.25, 0.5, 0.5], "location": "center", "near": [String]()]
                return [encoded(["type": "paired_answered", "request_id": id, "answer": "Last seen in the center.",
                                 "memory": ["status": "last_seen", "last_visible": hit, "current_location": NSNull()]])]
            }
        }
        let (store, dials) = try store(socket)
        try await store.record(frame, history: "pair-a")
        let answer = try await store.answer(Question("Where is the cup?"), history: "pair-a")
        guard case .lastSeen(let sighting) = answer.finding else { Issue.record("No sighting"); return }
        #expect(sighting.observationID == frame.id)
        #expect(try await store.forget(erasure, history: "pair-a") == 3)

        let sent = socket.sent
        #expect(sent.map { $0["type"] as? String } == ["paired_record", "paired_answer", "paired_forget"])
        let common: Set = ["type", "instance_id", "device_id", "request_id", "budget_ms"]
        for (packet, extra) in zip(sent, [["timestamp", "detections"], ["question"], ["cutoff"]]) {
            #expect(Set(packet.keys) == common.union(extra))
            #expect(packet["instance_id"] as? String == instance.uuidString.lowercased())
            #expect(packet["device_id"] as? String == "pair-a")
            #expect((1...3800).contains(try #require(packet["budget_ms"] as? Int)))
        }
        #expect(sent[0]["request_id"] as? String == seen)
        #expect(sent[0]["timestamp"] as? Double == frame.capturedAt)
        let detection = try #require((sent[0]["detections"] as? [JSON])?.first)
        #expect(Set(detection.keys) == ["label", "confidence", "bbox"])
        #expect(sent[1]["question"] as? String == "Where is the cup?")
        #expect(UUID(uuidString: try #require(sent[1]["request_id"] as? String)) != nil)
        #expect(sent[2]["request_id"] as? String == erasure.id.uuidString.lowercased())
        #expect(sent[2]["cutoff"] as? Double == erasure.cutoff)
        #expect(dials() == 1)
    }

    /// Copied from `PairedStore.answer` at ae32ee8, run in process on this file's fictional cup.
    @Test func `answers from the real store decode`() async throws {
        let answers = [
            #"""
            {"answer": "The last cup sighting was at 2023-11-14T22:13:20.125Z, in the center of the frame. Its current location is unknown.", "memory": {"status": "last_seen", "last_visible": {"entity_id": "c7dc8750e4ade6e18571cf43", "label": "cup", "track_id": null, "identity_source": "observation", "timestamp": 1700000000.125, "timebase": "unix", "frame_id": "0b0e5c6e-6d0c-4a1e-9f0a-0c9d6f2f7a11", "bbox": [0.25, 0.25, 0.5, 0.5], "location": "center", "confidence": 0.5, "near": []}, "current_location": null}}
            """#,
            #"""
            {"answer": "I have no matching visual observation. The current location is unknown.", "memory": {"status": "unknown", "last_visible": null, "current_location": null}}
            """#,
            #"""
            {"answer": "Which object do you mean? I found cup (center), cup (bottom right). The current location is unknown.", "memory": {"status": "ambiguous", "last_visible": null, "current_location": null, "candidates": [{"entity_id": "e23be32832c4101a26c035ee", "label": "cup", "track_id": null, "identity_source": "observation", "timestamp": 1700000005.0, "timebase": "unix", "frame_id": "1b0e5c6e-6d0c-4a1e-9f0a-0c9d6f2f7a11", "bbox": [0.25, 0.25, 0.5, 0.5], "location": "center", "confidence": 0.5, "near": []}, {"entity_id": "af3ec0ae8277ba0b7b4621e6", "label": "cup", "track_id": null, "identity_source": "observation", "timestamp": 1700000005.0, "timebase": "unix", "frame_id": "1b0e5c6e-6d0c-4a1e-9f0a-0c9d6f2f7a11", "bbox": [0.7, 0.7, 0.9, 0.9], "location": "bottom right", "confidence": 0.75, "near": ["book"]}]}}
            """#
        ]
        let next = Counter()
        let socket = ScriptedSocket(instance) { packet in
            var reply = try! JSONSerialization.jsonObject(with: Data(answers[next.next()].utf8)) as! JSON
            reply["type"] = "paired_answered"
            reply["request_id"] = packet["request_id"]
            return [encoded(reply)]
        }
        let (store, _) = try store(socket)
        func ask() async throws -> Answer.Finding { try await store.answer(Question("Where is the cup?"), history: "a").finding }
        guard case .lastSeen(let hit) = try await ask() else { Issue.record("No sighting"); return }
        #expect(hit.seenAt == 1_700_000_000.125 && hit.region == .center && hit.near.isEmpty)
        #expect(try await ask() == .unknown)
        guard case .ambiguous(let choices) = try await ask() else { Issue.record("No choices"); return }
        #expect(choices.map(\.region) == [.center, .bottomRight])
        #expect(choices.last?.near == ["book"])
    }

    @Test func `a measured blank sends an empty list`() async throws {
        let socket = ScriptedSocket(instance) { [encoded(["type": "paired_recorded", "request_id": $0["request_id"]!])] }
        let (store, _) = try store(socket)
        try await store.record(Observation(id: UUID(), capturedAt: 5, objects: []), history: "a")
        #expect((socket.sent[0]["detections"] as? [JSON])?.isEmpty == true)
    }

    /// Someone else can own the port at either step, and can change between them.
    @Test(arguments: ["missing", "version", "other", "malformed"], [true, false])
    func `a server without the expected instance receives nothing`(problem: String, inStatus: Bool) async throws {
        let bad = switch problem {
        case "missing": ""
        case "version": offer(instance, version: 2)
        case "other": offer(UUID())
        default: #","paired_store":{"version":1,"instance_id":"none"}"#
        }
        let wrong = ScriptedSocket(status: inStatus ? bad : offer(instance), acknowledgement: inStatus ? offer(instance) : bad)
        let right = ScriptedSocket(instance) { [encoded(["type": "paired_forgotten", "request_id": $0["request_id"]!, "deleted": 0])] }
        let (store, dials) = try store(wrong, right)
        await #expect(throws: (any Error).self) { try await store.forget(erasure, history: "a") }
        #expect(wrong.sent.isEmpty && wrong.isCancelled)
        #expect(wrong.isStarted == !inStatus)
        // Nothing was sent, so the owner may start the right server and try again.
        #expect(try await store.forget(erasure, history: "a") == 0)
        #expect(dials() == 2)
    }

    @Test func `another instance is reported as such`() async throws {
        for socket in [ScriptedSocket(UUID()), ScriptedSocket(status: offer(instance), acknowledgement: offer(UUID())), ScriptedSocket()] {
            let (store, _) = try store(socket)
            await #expect(throws: Failure.wrongInstance) { try await store.record(frame, history: "a") }
        }
    }

    /// The reply may belong to an earlier request, an older contract or nobody.
    @Test(arguments: ["other id", "no id", "wrong kind", "legacy", "legacy error", "unknown code", "negative", "text"])
    func `a reply that does not match never counts`(problem: String) async throws {
        let socket = ScriptedSocket(instance) { packet in
            let id = packet["request_id"]!
            return switch problem {
            case "other id": [encoded(["type": "paired_forgotten", "request_id": UUID().uuidString, "deleted": 1])]
            case "no id": [encoded(["type": "paired_forgotten", "deleted": 1])]
            case "wrong kind": [encoded(["type": "paired_recorded", "request_id": id])]
            case "legacy": [encoded(["type": "memory_forgotten", "deleted": 1])]
            case "legacy error": [encoded(["type": "error", "message": "Invalid"])]
            case "unknown code": [encoded(["type": "paired_error", "request_id": id, "code": "surprise"])]
            case "negative": [encoded(["type": "paired_forgotten", "request_id": id, "deleted": -1])]
            default: ["not json"]
            }
        }
        let (store, dials) = try store(socket, ScriptedSocket(instance))
        await #expect(throws: (any Error).self) { try await store.forget(erasure, history: "a") }
        #expect(await store.isClosed && socket.isCancelled)
        await #expect(throws: Failure.closed) { try await store.forget(erasure, history: "a") }
        #expect(dials() == 1)
        #expect(socket.sent.count == 1)
    }

    @Test func `a repeated reply cannot answer the next request`() async throws {
        let socket = ScriptedSocket(instance) { packet in
            let reply = encoded(["type": "paired_forgotten", "request_id": packet["request_id"]!, "deleted": 4])
            return [reply, reply]
        }
        let (store, _) = try store(socket)
        #expect(try await store.forget(erasure, history: "a") == 4)
        await #expect(throws: Failure.unexpectedReply) {
            try await store.forget(Erasure(id: UUID(), cutoff: 9), history: "a")
        }
        #expect(await store.isClosed)
    }

    @Test(arguments: [("stale", BridgeFault.stale), ("invalid", .invalid), ("conflict", .conflict),
                      ("expired", .unavailable), ("unavailable", .unavailable)])
    func `a refusal keeps the connection`(code: String, fault: BridgeFault) async throws {
        let calls = Counter()
        let socket = ScriptedSocket(instance) { packet in
            calls.next() == 0
                ? [encoded(["type": "paired_error", "request_id": packet["request_id"]!, "code": code])]
                : [encoded(["type": "paired_forgotten", "request_id": packet["request_id"]!, "deleted": 2])]
        }
        let (store, dials) = try store(socket)
        await #expect(throws: fault) { try await store.forget(erasure, history: "a") }
        #expect(try await store.forget(erasure, history: "a") == 2)
        #expect(dials() == 1)
    }

    @Test(arguments: ["instance", "session", "closed"]) func `a lost session closes the store`(code: String) async throws {
        let socket = ScriptedSocket(instance) {
            [encoded(["type": "paired_error", "request_id": $0["request_id"]!, "code": code])]
        }
        let (store, dials) = try store(socket)
        await #expect(throws: Failure.closed) { try await store.record(frame, history: "a") }
        #expect(await store.isClosed && socket.isCancelled)
        #expect(dials() == 1)
    }

    @Test func `one store serves one history and never uses the old forget`() async throws {
        let socket = ScriptedSocket(instance) { [encoded(["type": "paired_recorded", "request_id": $0["request_id"]!])] }
        let (store, _) = try store(socket)
        await #expect(throws: BridgeFault.invalid) { try await store.forget(history: "a") }
        #expect(socket.sent.isEmpty && !socket.isStarted)
        try await store.record(frame, history: "a")
        await #expect(throws: BridgeFault.invalid) { try await store.record(frame, history: "b") }
        #expect(socket.sent.count == 1)
        #expect(await !store.isClosed)
    }

    /// Connecting uses up the same deadline, so the server never gets more time than the caller has.
    @Test func `the budget shrinks while connecting and nothing is sent without one`() async throws {
        let answer: @Sendable (JSON) -> [String] = {
            [encoded(["type": "paired_forgotten", "request_id": $0["request_id"]!, "deleted": 0])]
        }
        let slow = ScriptedSocket(instance, statusDelay: .milliseconds(300), respond: answer)
        let (first, _) = try store(slow, deadline: .milliseconds(1000))
        _ = try await first.forget(erasure, history: "a")
        #expect(try #require(slow.sent[0]["budget_ms"] as? Int) <= 500)

        let late = ScriptedSocket(instance, statusDelay: .milliseconds(150), respond: answer)
        let (second, _) = try store(late, deadline: .milliseconds(340))
        await #expect(throws: BridgeFault.unavailable) { try await second.forget(erasure, history: "a") }
        #expect(late.sent.isEmpty)
        #expect(try await second.forget(erasure, history: "a") == 0)
    }

    /// A frame has no result to read, so only the reply's type shows that the server stored it.
    @Test(arguments: ["paired_forgotten", "paired_answered", "memory_forgotten"])
    func `another kind of reply never counts as a stored frame`(type: String) async throws {
        let socket = ScriptedSocket(instance) { [encoded(["type": type, "request_id": $0["request_id"]!, "deleted": 1])] }
        let (store, _) = try store(socket)
        await #expect(throws: Failure.unexpectedReply) { try await store.record(frame, history: "a") }
        #expect(await store.isClosed)
    }

    /// A saved frame cannot show where something is now.
    @Test(arguments: ["none", "place", "object", "missing"]) func `an answer that claims a current location is refused`(claim: String) async throws {
        let socket = ScriptedSocket(instance) { packet in
            var memory: JSON = ["status": "unknown", "last_visible": NSNull()]
            switch claim {
            case "none": memory["current_location"] = NSNull()
            case "place": memory["current_location"] = "kitchen"
            case "object": memory["current_location"] = ["location": "center"]
            default: break
            }
            return [encoded(["type": "paired_answered", "request_id": packet["request_id"]!, "answer": "None.", "memory": memory])]
        }
        let (store, _) = try store(socket)
        if claim == "none" {
            #expect(try await store.answer(Question("Where is the cup?"), history: "a").finding == .unknown)
        } else {
            await #expect(throws: (any Error).self) { try await store.answer(Question("Where is the cup?"), history: "a") }
        }
    }

    /// The instance is right, but this server may be loading models, saving to disk or using a cloud service.
    @Test(arguments: [#""status":"starting","memory_only":true,"processing_mode":"split""#,
                      #""status":"ready","memory_only":false,"processing_mode":"split""#,
                      #""status":"ready","memory_only":true,"processing_mode":"full""#])
    func `the right server in the wrong mode receives nothing`(profile: String) async throws {
        let socket = ScriptedSocket(profile: profile, status: offer(instance), acknowledgement: offer(instance))
        let (store, _) = try store(socket)
        await #expect(throws: Failure.wrongProfile) { try await store.record(frame, history: "a") }
        #expect(socket.sent.isEmpty && !socket.isStarted && socket.isCancelled)
    }

    @Test func `a second call is refused while one is running and does not disturb it`() async throws {
        let socket = ScriptedSocket(instance)
        let (store, _) = try store(socket)
        let first = Task { try await store.forget(erasure, history: "a") }
        try await until { socket.sent.count == 1 }
        await #expect(throws: Failure.busy) { try await store.record(frame, history: "a") }
        socket.deliver(["type": "paired_forgotten", "request_id": erasure.id.uuidString, "deleted": 2])
        #expect(try await first.value == 2)
        #expect(socket.sent.count == 1)
        #expect(await !store.isClosed)
    }

    /// The bridge cancels a call it gives up on. Waiting for the reply could match it to the next request.
    @Test func `cancelling a call closes the store at once`() async throws {
        let socket = ScriptedSocket(instance)
        let (store, _) = try store(socket, deadline: .seconds(30))
        let waiting = Task { try await store.forget(erasure, history: "a") }
        try await until { socket.sent.count == 1 }
        let start = ContinuousClock.now
        waiting.cancel()
        await #expect(throws: (any Error).self) { try await waiting.value }
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await store.isClosed && socket.isCancelled)
    }

    @Test func `a released store closes its connection`() async throws {
        let socket = ScriptedSocket(instance) { [encoded(["type": "paired_recorded", "request_id": $0["request_id"]!])] }
        do {
            let (store, _) = try store(socket)
            try await store.record(frame, history: "a")
            #expect(!socket.isCancelled)
        }
        try await until { socket.isCancelled }
    }

    @Test func `the server never gets more than four seconds`() async throws {
        let socket = ScriptedSocket(instance) { [encoded(["type": "paired_recorded", "request_id": $0["request_id"]!])] }
        let (store, _) = try store(socket, deadline: .seconds(30))
        try await store.record(frame, history: "a")
        #expect(socket.sent[0]["budget_ms"] as? Int == 4000)
    }

    @Test(arguments: ["none", "id", "error"]) func `the older store refuses an answer to another question`(wrong: String) async throws {
        let socket = ScriptedSocket { packet in
            var reply: JSON = ["type": "user_prompt_response", "answer": "None.",
                               "response_id": wrong == "id" ? UUID().uuidString : packet["prompt_id"]!,
                               "memory": ["status": "unknown", "last_visible": NSNull(), "current_location": NSNull()] as JSON]
            if wrong == "error" { reply["error"] = "failed" }
            return [encoded(reply)]
        }
        let store = try LoopbackEvidenceStore(port: 1024, deadline: .seconds(4)) { _ in socket }
        if wrong == "none" {
            #expect(try await store.answer(Question("Where is the cup?"), history: "a").finding == .unknown)
        } else {
            await #expect(throws: Failure.unexpectedReply) { try await store.answer(Question("Where is the cup?"), history: "a") }
        }
    }

    /// A proxy or a redirect would carry the grant and the evidence off this Mac. Nothing here is started.
    @Test func `the connection uses no proxy, redirect, cookie, cache or saved login`() async throws {
        let connection = LoopbackConnection(port: 1024, grant: UUID())
        defer { connection.cancel() }
        let config = connection.session.configuration
        #expect(config.connectionProxyDictionary?.isEmpty == true)
        #expect(config.httpCookieStorage == nil && config.urlCache == nil && config.urlCredentialStorage == nil)
        #expect(config.timeoutIntervalForRequest == 3600)
        #expect(connection.socket.maximumMessageSize == 64 * 1024)

        let from = try #require(connection.statusRequest.url)
        let response = try #require(HTTPURLResponse(url: from, statusCode: 302, httpVersion: nil, headerFields: nil))
        let followed = await withCheckedContinuation { done in
            connection.urlSession(connection.session, task: connection.socket, willPerformHTTPRedirection: response,
                                  newRequest: connection.statusRequest) { done.resume(returning: $0) }
        }
        #expect(followed == nil)
    }

    /// Builds the two requests without sending either.
    @Test func `the grant travels only in the header of both requests`() throws {
        let grant = UUID()
        let paired = LoopbackConnection(port: 1024, grant: grant)
        defer { paired.cancel() }
        let requests = [paired.statusRequest, try #require(paired.socketRequest)]
        #expect(requests.map { $0.url?.absoluteString } == ["http://127.0.0.1:1024/status", "ws://127.0.0.1:1024/ios"])
        for request in requests {
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(grant.uuidString.lowercased())")
            let others = (request.allHTTPHeaderFields ?? [:]).filter { $0.key != "Authorization" }
            #expect(!others.values.contains { $0.localizedCaseInsensitiveContains(grant.uuidString) })
        }
        let older = LoopbackConnection(port: 1024)
        defer { older.cancel() }
        for request in [older.statusRequest, try #require(older.socketRequest)] {
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        }
    }

    @Test func `the instance ID cannot double as the grant`() throws {
        #expect(throws: Failure.invalidGrant) { try LoopbackEvidenceStore(port: 1024, instance: instance, grant: instance) }
        #expect(throws: Failure.invalidPort) { try LoopbackEvidenceStore(port: 80, instance: instance, grant: UUID()) }
        _ = try LoopbackEvidenceStore(port: 1024, instance: instance, grant: UUID())  // Connects on first use only.
    }

    @Test func `the older store ignores the offer and keeps its messages`() async throws {
        let socket = ScriptedSocket(instance) { _ in [encoded(["type": "memory_forgotten", "deleted": 2])] }
        let store = try LoopbackEvidenceStore(port: 1024, deadline: .seconds(4)) { _ in socket }
        #expect(try await store.forget(erasure, history: "a") == 2)
        #expect(socket.sent.first as? [String: String] == ["type": "forget_memory", "device_id": "a"])
    }

    // MARK: With both bridges

    private final class Wire: BridgeTransport {
        private let peer = Mutex(Peer())
        private let log = Mutex<[String]>([])
        var bufferedBytes: Int { 0 }
        /// Every packet sent this way.
        var sent: [String] { log.withLock { $0 } }
        func connect(_ link: BridgeLink) { peer.withLock { $0.link = link } }
        func send(_ frame: Data) -> Bool {
            log.withLock { $0.append(String(decoding: frame, as: UTF8.self)) }
            return peer.withLock { $0.link?.receive(frame) } ?? false
        }
    }

    private func until(_ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while await !condition() {
            try #require(ContinuousClock.now < end, "Timed out waiting")
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @discardableResult
    private func join(_ phone: PhoneBridge, _ mac: MacBridge) async throws -> (toMac: Wire, toPhone: Wire) {
        let (a, b) = (Wire(), Wire())
        let (handset, desktop) = (BridgeLink(transport: a), BridgeLink(transport: b))
        a.connect(desktop)
        b.connect(handset)
        await mac.setAccepting([.observations, .questions])
        Task { await phone.run(on: handset) }
        Task { await mac.run(on: desktop) }
        try await until { await phone.status.phase == .ready }
        return (a, b)
    }

    /// The service is still answering the first of four questions when the owner taps Forget.
    @Test func `forget reaches the service next and abandoned questions never do`() async throws {
        let socket = ScriptedSocket(instance) { packet in
            let id = packet["request_id"]!
            return switch packet["type"] as! String {
            case "paired_record": [encoded(["type": "paired_recorded", "request_id": id])]
            case "paired_forget": [encoded(["type": "paired_forgotten", "request_id": id, "deleted": 1])]
            default: []  // The test answers this one.
            }
        }
        func answer(_ packet: JSON) {
            let memory: JSON = ["status": "unknown", "last_visible": NSNull(), "current_location": NSNull()]
            socket.deliver(["type": "paired_answered", "request_id": packet["request_id"]!, "answer": "None.", "memory": memory])
        }
        let (store, dials) = try store(socket)
        let pair = UUID()
        let phone = PhoneBridge(pairID: pair, labels: ["cup"])
        let mac = MacBridge(pairID: pair, labels: ["cup"], store: store)
        let wires = try await join(phone, mac)
        try await phone.setSharing([.observations, .questions])
        let erased = try Observation(id: UUID(), capturedAt: Date.now.timeIntervalSince1970, objects: frame.objects)
        try await phone.share(erased)
        try await until { await phone.status.lastRecorded == erased.id }

        let questions = (0..<4).map { index in Task { try await phone.ask(Question("Question \(index)")) } }
        func acknowledged(_ kind: String) -> Int {
            let ids = Set(wires.toMac.sent.filter { $0.contains("\"\(kind)\"") }.compactMap { $0.firstMatch(of: #/"id":"([^"]+)"/#)?.1 })
            return ids.count { id in wires.toPhone.sent.contains { $0.contains("\"ack\"") && $0.contains(id) } }
        }
        try await until { acknowledged("ask") == 4 && socket.sent.count == 2 }
        let forget = Task { try await phone.forget() }
        try await until { acknowledged("forget") == 1 }
        #expect(socket.sent.count == 2)  // Never two requests at once.
        answer(socket.sent[1])

        #expect(try await forget.value == 1)
        for question in questions { await #expect(throws: BridgeError.superseded) { try await question.value } }
        #expect(socket.sent.map { $0["type"] as? String } == ["paired_record", "paired_answer", "paired_forget"])
        #expect(try #require(socket.sent[2]["cutoff"] as? Double) >= erased.capturedAt)

        // The same connection still serves the next question and refuses the erased frame.
        await #expect(throws: BridgeError.notLive) { try await phone.share(erased) }
        let next = Task { try await phone.ask(Question("After forget")) }
        try await until { socket.sent.count == 4 }
        #expect(socket.sent[3]["question"] as? String == "After forget")
        answer(socket.sent[3])
        #expect(try await next.value.finding == .unknown)
        #expect(dials() == 1 && !socket.isCancelled)
        await phone.end()
        await mac.end()
    }

    private final class Outbox: BridgeTransport {
        private let log = Mutex<[Message]>([])
        var bufferedBytes: Int { 0 }
        var messages: [Message] { log.withLock { $0 } }
        func send(_ frame: Data) -> Bool {
            guard let message = try? Frame.decoded(frame).message else { return false }
            log.withLock { $0.append(message) }
            return true
        }
    }

    /// Frames 2, 3 and 4 wait behind a question. The Mac calls 2 stale, then gets it and the forget again.
    @Test(arguments: [true, false]) func `copies of a replaced frame and a forget never reach the service`(paired: Bool) async throws {
        let socket = paired ? ScriptedSocket(instance) : ScriptedSocket()
        let store = try LoopbackEvidenceStore(port: 1024, instance: paired ? instance : nil, deadline: .seconds(4)) { _ in socket }
        let pair = UUID(), session = UUID(), now = Date.now.timeIntervalSince1970
        let mac = MacBridge(pairID: pair, labels: ["cup"], store: store)
        let outbox = Outbox()
        let link = BridgeLink(transport: outbox)
        func send(_ message: Message) throws { link.receive(try Frame(session: session, message: message).encoded()) }
        func reply(_ expected: Message, times: Int = 1) async throws {
            try await until { outbox.messages.count { $0 == expected } == times }
        }
        /// Answers the latest request as this kind of service would.
        func serve(_ count: Int) async throws {
            try await until { socket.sent.count == count }
            let packet = socket.sent[count - 1]
            let memory: JSON = ["status": "unknown", "last_visible": NSNull(), "current_location": NSNull()]
            if let id = packet["frame_id"] { socket.deliver(["type": "live_update", "frame_id": id]) }
            let answer: JSON = switch packet["type"] as! String {
            case "paired_record": ["type": "paired_recorded", "request_id": packet["request_id"]!]
            case "paired_answer": ["type": "paired_answered", "request_id": packet["request_id"]!, "answer": "None.", "memory": memory]
            case "paired_forget": ["type": "paired_forgotten", "request_id": packet["request_id"]!, "deleted": 2]
            case "forget_memory": ["type": "memory_forgotten", "deleted": 2]
            case "user_prompt": ["type": "user_prompt_response", "response_id": packet["prompt_id"]!, "answer": "None.", "memory": memory]
            default: ["type": "frame_processed", "frame_id": packet["frame_id"]!]
            }
            socket.deliver(answer)
        }
        await mac.setAccepting([.observations, .questions])
        Task { await mac.run(on: link) }
        try send(.hello(pair: PairIdentity(pair).proof, scopes: [.observations, .questions]))
        let question = Request(id: UUID(), sequence: 1, sentAt: now, body: .ask(try Question("Where is the cup?")))
        try send(.request(question))
        try await until { socket.sent.count == 1 }
        let frames = try (2...4).map { sequence in
            let frame = try Observation(id: UUID(), capturedAt: now - 1 + Double(sequence) / 10, objects: frame.objects)
            return Request(id: frame.id, sequence: sequence, sentAt: now, body: .observe(frame))
        }
        for frame in frames { try send(.request(frame)) }
        try await reply(.fault(frames[0].id, .stale))

        try await serve(1)
        try await until { socket.sent.count == 2 }  // Frame 3 runs, so there is room again.
        try send(.request(frames[0]))
        try await reply(.fault(frames[0].id, .stale), times: 2)
        try await serve(2)
        try await serve(3)
        try await reply(.result(frames[2].id, .recorded))
        let forget = Request(id: UUID(), sequence: 5, sentAt: now, body: .forget)
        try send(.request(forget))
        try await serve(4)
        try await reply(.result(forget.id, .forgotten(2)))
        try send(.request(frames[0]))
        try send(.request(forget))
        try await reply(.result(forget.id, .forgotten(2)), times: 2)
        #expect(socket.sent.count == 4)
        let ids = socket.sent.compactMap { ($0["frame_id"] ?? ($0["type"] as? String == "paired_record" ? $0["request_id"] : nil)) as? String }
        #expect(ids.map { $0.uppercased() } == [frames[1], frames[2]].map(\.id.uuidString))
        await mac.end()
    }

    @Test func `a forget whose reply is lost finishes once on a new connection`() async throws {
        let server = PairedServer()
        func connection() throws -> LoopbackEvidenceStore {
            try LoopbackEvidenceStore(port: 1024, instance: server.instance, deadline: .milliseconds(400)) { _ in server.socket() }
        }
        let pair = UUID()
        let phone = PhoneBridge(pairID: pair, labels: ["cup"])
        let old = try connection()
        let mac = MacBridge(pairID: pair, labels: ["cup"], store: old)
        try await join(phone, mac)
        try await phone.setSharing([.observations, .questions])
        let erased = try Observation(id: UUID(), capturedAt: Date.now.timeIntervalSince1970, objects: frame.objects)
        try await phone.share(erased)
        try await until { await phone.status.lastRecorded == erased.id }

        server.state.withLock { $0.losesNextForgetReply = true }
        let forget = Task { try await phone.forget() }
        try await until { await old.isClosed }
        await mac.replaceStore(with: try connection())
        #expect(try await forget.value == 1)
        #expect(server.state.withLock { $0.receipts.count } == 1)
        let newer = try Observation(id: UUID(), capturedAt: Date.now.timeIntervalSince1970, objects: frame.objects)
        try await phone.share(newer)
        try await until { await phone.status.lastRecorded == newer.id }
        #expect(server.state.withLock { Set($0.rows.keys) } == [newer.id.uuidString.lowercased()])
        #expect(server.state.withLock { $0.refusals } == [])
        await phone.end()
        await mac.end()
    }

    /// A restarted server has a new instance, so work meant for the old one must not reach it.
    @Test func `a restarted server gets no request meant for the old one`() async throws {
        let (before, after) = (PairedServer(), PairedServer())
        let useNew = Mutex(false)
        let store = try LoopbackEvidenceStore(port: 1024, instance: before.instance, deadline: .milliseconds(400)) { _ in
            useNew.withLock { $0 } ? after.socket() : before.socket()
        }
        useNew.withLock { $0 = true }
        await #expect(throws: Failure.wrongInstance) { try await store.forget(erasure, history: "a") }
        #expect(after.state.withLock { $0.receipts.isEmpty && $0.refusals.isEmpty })
    }
}
#endif
