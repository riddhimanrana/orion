import Foundation
import Synchronization
import Testing
@testable import OrionBridge

/// Holds each call until the test lets it go, so packets pile up behind it.
private actor GatedStore: EvidenceStore {
    private(set) var recorded: [UUID] = []
    private(set) var started = 0
    private var gate: [CheckedContinuation<Void, Never>] = []
    private var open = false

    func release() {
        open = true
        for caller in gate { caller.resume() }
        gate = []
    }
    private func pass() async {
        started += 1
        if !open { await withCheckedContinuation { gate.append($0) } }
    }
    func record(_ observation: Observation, history: String) async { await pass(); recorded.append(observation.id) }
    func answer(_ question: Question, history: String) async throws -> Answer {
        await pass()
        return try Answer(text: "Nothing.", finding: .unknown)
    }
    func forget(history: String) async -> Int { await pass(); defer { recorded = [] }; return recorded.count }
}

/// Keeps what a bridge sends, and delivers nothing.
private final class Outbox: BridgeTransport {
    private let sent = Mutex<[Frame]>([])
    var bufferedBytes: Int { 0 }
    var frames: [Frame] { sent.withLock { $0 } }
    var messages: [Message] { frames.map(\.message) }
    func send(_ frame: Data) -> Bool {
        guard let message = try? Frame.decoded(frame) else { return false }
        sent.withLock { $0.append(message) }
        return true
    }
}

/// Packets can arrive faster than a bridge reads them. The link in front of it must stay small, and packets
/// still waiting there must not outlive the owner's choice.
struct BacklogTests {
    @Test func `a link keeps the newest 64 packets and nothing after it closes`() async throws {
        let link = BridgeLink(transport: Outbox())
        let packets = try (0..<1000).map { _ in try Frame(session: UUID(), message: .bye).encoded() }
        for packet in packets { #expect(link.receive(packet)) }
        #expect(link.receive(Frame.magic + Data(count: Frame.byteLimit)))  // Too large, so it takes no place.
        link.close()
        #expect(link.receive(packets[0]))
        var kept: [Data] = []
        for await packet in try #require(link.claim()) { kept.append(packet) }
        #expect(kept == packets.suffix(64))
    }

    /// A phone that ignores every limit. `count` requests arrive while the store is busy with the first.
    private struct Flood {
        let store = GatedStore()
        let mac: MacBridge
        let link: BridgeLink
        let outbox = Outbox()
        let session = UUID()

        init() async throws {
            mac = MacBridge(pairID: pairA, labels: labels, store: store)
            link = BridgeLink(transport: outbox)
            await mac.setAccepting([.observations, .questions])
            let (mac, link) = (mac, link)
            Task { await mac.run(on: link) }
            let hello = Message.hello(pair: PairIdentity(pairA).proof, scopes: [.observations, .questions])
            link.receive(try Frame(session: session, message: hello).encoded())
            try await until { await mac.status.phase == .ready }
        }

        @discardableResult
        func send(_ count: Int, from first: Int, asking: Bool = false) throws -> UUID? {
            var last: UUID?
            for index in first..<(first + count) {
                let now = Date.now.timeIntervalSince1970
                let frame = try observation(at: now)
                let request = Request(id: frame.id, sequence: index, sentAt: now,
                                      body: asking ? .ask(try Question("Where is the cup?")) : .observe(frame))
                link.receive(try Frame(session: session, message: .request(request)).encoded())
                last = frame.id
            }
            return last
        }
    }

    enum Stop: CaseIterable { case end, withdraw, close }

    @Test(arguments: Stop.allCases) func `a flood stays bounded and stops with the owner`(how: Stop) async throws {
        let flood = try await Flood()
        let (mac, store) = (flood.mac, flood.store)
        try flood.send(1, from: 1)
        try await until { await store.started == 1 }
        try flood.send(3000, from: 2)
        switch how {
        case .end: await mac.end()
        case .withdraw: await mac.setAccepting([])
        case .close:
            flood.link.close()
            try await until { await mac.status.phase == .idle }
        }
        try flood.send(500, from: 4000)
        await store.release()
        try await Task.sleep(for: .milliseconds(200))
        // Only the call that was already running may finish.
        #expect(await store.started == 1)
        #expect(await mac.status.active.isEmpty)
        await mac.end()

        // The next connection is not affected.
        let phone = PhoneBridge(pairID: pairA, labels: labels)
        let (a, b, _) = Pipe.pair()
        Task { await phone.run(on: a) }
        Task { await mac.run(on: b) }
        await mac.setAccepting([.observations, .questions])
        try await until { (try? await phone.setSharing([.observations, .questions])) == [.observations, .questions] }
        let frame = try observation(at: Date.now.timeIntervalSince1970)
        try await phone.share(frame)
        try await until { await phone.status.lastRecorded == frame.id }
        #expect(await store.recorded.last == frame.id)
        #expect(await store.recorded.count <= 2)
        await phone.end()
        await mac.end()
    }

    /// One runs. Behind it wait eight questions, or two frames, as many as an honest phone can have sent.
    @Test(arguments: [(true, 9), (false, 3)]) func `a flood behind a slow store reaches it a few at a time`(asking: Bool, runs: Int) async throws {
        let flood = try await Flood()
        try flood.send(1, from: 1, asking: asking)
        try await until { await flood.store.started == 1 }
        var last: UUID?
        for burst in 0..<20 {
            last = try flood.send(100, from: 2 + burst * 100, asking: asking)
            try await Task.sleep(for: .milliseconds(2))
        }
        // The link keeps the newest packets in order, so this reply means the Mac has read all of them.
        let final = try #require(last)
        try await until { flood.outbox.messages.contains(asking ? .fault(final, .busy) : .ack(final)) }
        await flood.store.release()
        try await until { await flood.store.started >= runs }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await flood.store.started == runs)
        await flood.mac.end()
    }

    /// The other direction. The Mac answers and confirms far too often, then the phone's owner stops.
    @Test func `replies still waiting when the phone ends change nothing`() async throws {
        let outbox = Outbox()
        let link = BridgeLink(transport: outbox)
        let phone = PhoneBridge(pairID: pairA, labels: labels)
        Task { await phone.run(on: link) }
        try await until { !outbox.frames.isEmpty }
        let session = outbox.frames[0].session
        for _ in 0..<3000 {
            link.receive(try Frame(session: session, message: .welcome(scopes: [.observations, .questions], window: 4)).encoded())
            link.receive(try Frame(session: session, message: .result(UUID(), .recorded)).encoded())
        }
        await phone.end()
        let ended = await phone.status
        try await Task.sleep(for: .milliseconds(100))
        #expect(await phone.status == ended)
        #expect(ended.phase == .idle && ended.recorded == 0 && ended.active.isEmpty)
    }
}
