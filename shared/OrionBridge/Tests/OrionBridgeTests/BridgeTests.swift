import Foundation
import Synchronization
import Testing
@testable import OrionBridge

/// The bridge that runs a link keeps it. Two test channels that kept each other would never be released.
struct Peer { weak var link: BridgeLink? }

/// Delivers frames straight to the other side's link. No network.
final class Pipe: BridgeTransport {
    private let peer = Mutex(Peer())
    private let full = Mutex(false)
    var bufferedBytes: Int { full.withLock { $0 } ? .max : 0 }
    func block(_ value: Bool) { full.withLock { $0 = value } }
    func send(_ frame: Data) -> Bool { peer.withLock { $0.link?.receive(frame) } ?? false }

    static func pair() -> (phone: BridgeLink, mac: BridgeLink, phonePipe: Pipe) {
        let (a, b) = (Pipe(), Pipe())
        let (phone, mac) = (BridgeLink(transport: a), BridgeLink(transport: b))
        a.peer.withLock { $0.link = mac }
        b.peer.withLock { $0.link = phone }
        return (phone, mac, a)
    }
}

actor FakeStore: EvidenceStore {
    struct PrivateDetail: Error { let path = "/private/evidence.sqlite" }
    var frames: [UUID] = []
    var histories: Set<String> = []
    var hang = false
    var fail = false
    func set(hang: Bool = false, fail: Bool = false) { (self.hang, self.fail) = (hang, fail) }

    func record(_ observation: Observation, history: String) async throws {
        histories.insert(history)
        frames.append(observation.id)
    }
    func answer(_ question: Question, history: String) async throws -> Answer {
        histories.insert(history)
        if hang { try await Task.sleep(for: .seconds(60)) }
        if fail { throw PrivateDetail() }
        return try Answer(text: "\(frames.count) frames", finding: .unknown)
    }
    func forget(history: String) async throws -> Int {
        defer { frames = [] }
        return frames.count
    }
}

/// Follows receipts/bridge/persistence-contract.md in memory.
actor PairedStore: EvidenceStore {
    private(set) var frames: [UUID] = []
    private(set) var erasures: [Erasure] = []
    private var cutoff = -TimeInterval.infinity
    private var last: (id: UUID, count: Int)?
    private var losesReply = false
    func loseNextForgetReply() { losesReply = true }

    func record(_ observation: Observation, history: String) async throws {
        guard observation.capturedAt > cutoff else { throw BridgeFault.stale }
        if !frames.contains(observation.id) { frames.append(observation.id) }
    }
    func answer(_ question: Question, history: String) async throws -> Answer {
        try Answer(text: "\(frames.count) frames", finding: .unknown)
    }
    func forget(history: String) async throws -> Int { throw BridgeFault.invalid }
    func forget(_ erasure: Erasure, history: String) async throws -> Int {
        erasures.append(erasure)
        if last?.id != erasure.id {
            last = (erasure.id, frames.count)
            cutoff = max(cutoff, erasure.cutoff)
            frames = []
        }
        if losesReply { losesReply = false; throw BridgeFault.unavailable }
        return last!.count
    }
}

func until(_ limit: Duration = .seconds(5), _ condition: () async -> Bool) async throws {
    let end = ContinuousClock.now + limit
    while await !condition() {
        try #require(ContinuousClock.now < end, "Timed out waiting")
        try await Task.sleep(for: .milliseconds(5))
    }
}

struct BridgeTests {
    let store = FakeStore()
    let phone: PhoneBridge
    let mac: MacBridge

    init() {
        var limits = BridgeLimits(labels: labels)
        limits.firstRetry = .milliseconds(30)
        limits.maxRetry = .milliseconds(60)
        limits.questionDeadline = .milliseconds(600)
        limits.storeDeadline = .milliseconds(200)
        phone = PhoneBridge(pairID: pairA, limits: limits)
        mac = MacBridge(pairID: pairA, limits: limits, store: store)
    }

    func connect() async throws -> (BridgeLink, BridgeLink, Pipe) {
        let (a, b, pipe) = Pipe.pair()
        Task { await phone.run(on: a) }
        Task { await mac.run(on: b) }
        try await until { await phone.status.phase == .ready }
        return (a, b, pipe)
    }

    func now() -> TimeInterval { Date.now.timeIntervalSince1970 }

    @Test func `share, ask and forget through both actors`() async throws {
        _ = try await connect()
        await mac.setAccepting([.observations, .questions])
        #expect(try await phone.setSharing([.observations, .questions]) == [.observations, .questions])
        let frame = try observation(at: now())
        try await phone.share(frame)
        try await until { await phone.status.lastRecorded == frame.id }
        #expect(try await phone.ask(Question("Where is the cup?")).text == "1 frames")
        #expect(try await phone.forget() == 1)
        #expect(await store.histories == [MacBridge.history(for: pairA)])
        #expect(await mac.status.recorded == 1)
    }

    @Test func `questions asked together each get one answer`() async throws {
        _ = try await connect()
        await mac.setAccepting([.questions])
        try await phone.setSharing([.questions])
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<4 { group.addTask { try await phone.ask(Question("Where is the cup?")).text } }
            var count = 0
            for try await text in group { #expect(text == "0 frames"); count += 1 }
            #expect(count == 4)
        }
    }

    @Test func `cancelling a question returns promptly`() async throws {
        _ = try await connect()
        await mac.setAccepting([.questions])
        try await phone.setSharing([.questions])
        await store.set(hang: true)
        let task = Task { try await phone.ask(Question("Where is the cup?")) }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        await #expect(throws: BridgeError.cancelled) { try await task.value }
    }

    @Test func `a stuck or failing store becomes a code without its details`() async throws {
        _ = try await connect()
        await mac.setAccepting([.questions])
        try await phone.setSharing([.questions])
        await store.set(hang: true)
        await #expect(throws: BridgeError.rejected(.unavailable)) { try await phone.ask(Question("Where is the cup?")) }
        await store.set(fail: true)
        await #expect(throws: BridgeError.rejected(.unavailable)) { try await phone.ask(Question("Where is the cup?")) }
    }

    @Test func `a blocked channel times out, then a new link resumes`() async throws {
        let (a, b, pipe) = try await connect()
        await mac.setAccepting([.questions])
        try await phone.setSharing([.questions])
        pipe.block(true)
        await #expect(throws: BridgeError.timedOut) { try await phone.ask(Question("Where is the cup?")) }
        a.close()
        b.close()
        try await until { await phone.status.phase == .reconnecting }
        _ = try await connect()
        #expect(await phone.status.active == [.questions])
        #expect(try await phone.ask(Question("Where is the cup?")).text == "0 frames")
    }

    @Test func `a new link replaces the old one and ending clears everything`() async throws {
        let (old, _, _) = try await connect()
        await mac.setAccepting([.questions])
        try await phone.setSharing([.questions])
        _ = try await connect()
        old.close()  // A late callback from the retired channel changes nothing.
        try await Task.sleep(for: .milliseconds(20))
        #expect(await phone.status.phase == .ready)
        await store.set(hang: true)
        let waiting = Task { try await phone.ask(Question("Where is the cup?")) }
        try await Task.sleep(for: .milliseconds(20))
        await phone.end()
        await #expect(throws: BridgeError.disconnected) { try await waiting.value }
        #expect(await phone.status.requested.isEmpty)
        try await until { await mac.status.offered.isEmpty }
    }

    @Test func `the Mac actor drops its owner's choice on its own timer`() async throws {
        var limits = BridgeLimits(labels: labels)
        limits.reconnectGrace = .milliseconds(100)
        let mac = MacBridge(pairID: pairA, limits: limits, store: store)
        let (a, b, _) = Pipe.pair()
        Task { await phone.run(on: a) }
        Task { await mac.run(on: b) }
        await mac.setAccepting([.questions])
        try await until { await mac.status.phase == .ready }
        b.close()
        try await until { await mac.status.phase == .idle }
        try await until { await mac.status.accepting.isEmpty }
    }

    @Test func `a replaced store takes the waiting question and keeps the forget cutoff`() async throws {
        _ = try await connect()
        await mac.setAccepting([.observations, .questions])
        try await phone.setSharing([.observations, .questions])
        let erased = try observation(at: now())
        #expect(try await phone.forget() == 0)

        await store.set(hang: true)
        let answer = Task { try await phone.ask(Question("Where is the cup?")).text }
        try await Task.sleep(for: .milliseconds(50))
        let next = FakeStore()
        await mac.replaceStore(with: next)
        #expect(try await answer.value == "0 frames")

        // A faulty phone starts a new session and sends the frame from before the forget.
        let (a, b) = (Pipe.pair(), UUID())
        let link = a.mac
        Task { await mac.run(on: link) }
        try await until { await mac.status.phase == .waiting }
        let kept = try observation(at: now())
        func deliver(_ message: Message) throws { _ = link.receive(try Frame(session: b, message: message).encoded()) }
        try deliver(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations]))
        for (sequence, frame) in [erased, kept].enumerated() {
            try deliver(.request(Request(id: frame.id, sequence: sequence + 1, sentAt: now(), body: .observe(frame))))
        }
        try await until { await !next.frames.isEmpty }
        #expect(await next.frames == [kept.id])
        #expect(await store.frames.isEmpty)
    }

    @Test func `a store that keeps erasures survives a lost reply and a Mac restart`() async throws {
        let paired = PairedStore()
        let first = MacBridge(pairID: pairA, labels: labels, store: paired)
        await first.setAccepting([.observations])
        let (a, b, _) = Pipe.pair()
        Task { await phone.run(on: a) }
        Task { await first.run(on: b) }
        try await until { await phone.status.phase == .ready }
        try await phone.setSharing([.observations])
        let erased = try observation(at: now())
        try await phone.share(erased)
        try await until { await phone.status.lastRecorded == erased.id }
        await paired.loseNextForgetReply()
        #expect(try await phone.forget() == 1)
        let erasures = await paired.erasures
        #expect(erasures.count == 2 && erasures[0] == erasures[1])
        #expect(erasures[0].cutoff >= erased.capturedAt)
        await first.end()

        // A new Mac app has no cutoff of its own, so only the store can refuse the old frame.
        let mac = MacBridge(pairID: pairA, labels: labels, store: paired)
        await mac.setAccepting([.observations])
        let (link, session) = (Pipe.pair().mac, UUID())
        Task { await mac.run(on: link) }
        try await until { await mac.status.phase == .waiting }
        func deliver(_ message: Message) throws { _ = link.receive(try Frame(session: session, message: message).encoded()) }
        let kept = try observation(at: now())
        try deliver(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations]))
        for (sequence, frame) in [erased, kept].enumerated() {
            try deliver(.request(Request(id: frame.id, sequence: sequence + 1, sentAt: now(), body: .observe(frame))))
        }
        try await until { await mac.status.recorded == 1 }
        #expect(await paired.frames == [kept.id])
    }

    @Test func `status reaches an observer`() async throws {
        let seen = Task { () -> Bool in
            for await status in phone.statusUpdates where status.active == [.questions] { return true }
            return false
        }
        _ = try await connect()
        await mac.setAccepting([.questions])
        try await phone.setSharing([.questions])
        #expect(await seen.value)
    }
}
