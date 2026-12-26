import Foundation
import Synchronization
import Testing
@testable import OrionBridge

/// What the whole run knows. Frames and forgets are numbered in the order the owner made them.
private final class Truth: Sendable {
    struct State {
        var order = 0
        var frames: [UUID: Int] = [:]
        var erasedBefore = 0
        var running = 0
        var waiting = 0
        var broken: [String] = []
    }
    let state = Mutex(State())
    func next() -> Int { state.withLock { $0.order += 1; return $0.order } }
    func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100) < percent }
}

/// Loses and repeats frames, and sometimes reports a full buffer.
private final class BadPipe: BridgeTransport {
    private let peer = Mutex(Peer())
    var bufferedBytes: Int { Int.random(in: 0..<20) == 0 ? .max : 0 }
    func send(_ frame: Data) -> Bool {
        let link = peer.withLock { $0.link }
        for _ in 0..<[0, 1, 1, 1, 1, 2].randomElement()! { link?.receive(frame) }
        return true
    }
    static func pair() -> (phone: BridgeLink, mac: BridgeLink) {
        let (a, b) = (BadPipe(), BadPipe())
        let (phone, mac) = (BridgeLink(transport: a), BridgeLink(transport: b))
        a.peer.withLock { $0.link = mac }
        b.peer.withLock { $0.link = phone }
        return (phone, mac)
    }
}

/// Slow, failing, and often deaf to cancellation. It checks the rules at each commit.
private actor BadStore: EvidenceStore {
    let truth: Truth
    private var rows: Set<UUID> = []
    init(_ truth: Truth) { self.truth = truth }

    private func work<T>(_ body: () throws -> T) async throws -> T {
        truth.state.withLock {
            $0.running += 1
            if $0.running > 1 { $0.broken.append("Two store calls overlapped") }
        }
        defer { truth.state.withLock { $0.running -= 1 } }
        let delay = Duration.milliseconds(truth.chance(8) ? 200 : Int.random(in: 0...15))
        if truth.chance(50) { try await Task.sleep(for: delay) } else { await Task { try? await Task.sleep(for: delay) }.value }
        if truth.chance(5) { throw BridgeFault.unavailable }
        let value = try body()
        if truth.chance(5) { throw BridgeFault.unavailable }  // It worked, and nobody hears.
        return value
    }
    func record(_ observation: Observation, history: String) async throws {
        try await work {
            rows.insert(observation.id)
            truth.state.withLock {
                if $0.frames[observation.id]! < $0.erasedBefore { $0.broken.append("An erased frame was stored again") }
            }
        }
    }
    func answer(_ question: Question, history: String) async throws -> Answer {
        try await work { try Answer(text: rows.prefix(5).map(\.uuidString).joined(separator: " "), finding: .unknown) }
    }
    func forget(history: String) async throws -> Int {
        try await work { defer { rows = [] }; return rows.count }
    }
}

/// The public actors, as an app uses them: many tasks, cancelled at random, on links that come and go.
struct ActorTests {
    @Test(.timeLimit(.minutes(1)), arguments: 1...12) func `every caller returns and nothing erased comes back`(run: Int) async throws {
        var limits = BridgeLimits(labels: labels)
        (limits.firstRetry, limits.maxRetry) = (.milliseconds(10), .milliseconds(40))
        (limits.observationDeadline, limits.questionDeadline) = (.milliseconds(250), .milliseconds(300))
        (limits.controlDeadline, limits.storeDeadline) = (.milliseconds(400), .milliseconds(150))
        (limits.handshake, limits.reconnectGrace) = (.milliseconds(300), .milliseconds(300))
        (limits.consentCheck, limits.duplicateMemory) = (.milliseconds(100), .milliseconds(500))
        let truth = Truth()
        let phone = PhoneBridge(pairID: pairA, limits: limits)
        let mac = MacBridge(pairID: pairA, limits: limits, store: BadStore(truth))
        var links = BadPipe.pair()

        func connect() {
            links = BadPipe.pair()
            let (a, b) = links
            Task { await phone.run(on: a) }
            Task { await mac.run(on: b) }
        }
        /// Runs one call in its own task and sometimes cancels it.
        func call(_ body: @escaping @Sendable () async throws -> Void) {
            truth.state.withLock { $0.waiting += 1 }
            let task = Task {
                defer { truth.state.withLock { $0.waiting -= 1 } }
                try? await body()  // Failing is fine. Hanging is not.
            }
            if truth.chance(20) {
                Task {
                    try? await Task.sleep(for: .milliseconds(Int.random(in: 0...30)))
                    task.cancel()
                }
            }
        }

        connect()
        await mac.setAccepting([.observations, .questions])
        for _ in 0..<700 {
            switch Int.random(in: 0..<100) {
            case 0..<35:
                call {
                    let frame = try observation(at: Date.now.timeIntervalSince1970)
                    let order = truth.next()
                    truth.state.withLock { $0.frames[frame.id] = order }
                    try await phone.share(frame)
                }
            case 35..<60:
                call {
                    let asked = truth.state.withLock { $0.erasedBefore }
                    let answer = try await phone.ask(Question("Where is the cup?"))
                    truth.state.withLock { state in
                        let quoted = answer.text.split(separator: " ").map { state.frames[UUID(uuidString: String($0))!]! }
                        if quoted.contains(where: { $0 < asked }) { state.broken.append("An answer quoted an erased frame") }
                    }
                }
            case 60..<64:
                call {
                    let order = truth.next()
                    _ = try await phone.forget()
                    truth.state.withLock { $0.erasedBefore = max($0.erasedBefore, order) }
                }
            case 64..<71:
                let scopes: Set<SharingScope> = truth.chance(85) ? [.observations, .questions] : []
                call { try await phone.setSharing(scopes) }
            case 71..<74: await mac.setAccepting(truth.chance(20) ? [] : [.observations, .questions])
            case 74: links.phone.close(); links.mac.close()
            case 75..<77: connect(); await mac.setAccepting([.observations, .questions])
            case 77: await mac.replaceStore(with: BadStore(truth))
            case 78 where truth.chance(50): await phone.end(); connect()
            case 78: await mac.end(); connect(); await mac.setAccepting([.observations, .questions])
            default: break
            }
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...5)))
        }
        links.phone.close()
        links.mac.close()
        try await until(.seconds(20)) { truth.state.withLock { $0.waiting == 0 && $0.running == 0 } }
        #expect(truth.state.withLock { $0.broken }.isEmpty)

        // The same two actors still work on a good link with a good store.
        let store = FakeStore()
        await mac.replaceStore(with: store)
        var clean: [BridgeLink] = []
        var sharing = false
        // A busy test machine can use up the short greeting time set above, so reconnect as an app would.
        for _ in 1...5 where !sharing {
            let (a, b, _) = Pipe.pair()
            clean = [a, b]
            Task { await phone.run(on: a) }
            Task { await mac.run(on: b) }
            await mac.setAccepting([.observations, .questions])
            let end = ContinuousClock.now + .seconds(1)
            while !sharing, ContinuousClock.now < end {
                sharing = (try? await phone.setSharing([.observations, .questions])) == [.observations, .questions]
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try #require(sharing)
        try await until {
            _ = try? await phone.share(observation(at: Date.now.timeIntervalSince1970))
            return await phone.status.lastRecorded != nil
        }
        try await until { (try? await phone.ask(Question("Where is the cup?"))) != nil }
        try await until { (try? await phone.forget()) != nil }
        #expect(await store.frames.isEmpty)
        for link in clean { link.close() }
    }
}
