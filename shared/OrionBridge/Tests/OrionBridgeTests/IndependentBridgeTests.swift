// The lead's independent test of 8e30c84, unchanged below this line.
import Foundation
import Testing
@testable import OrionBridge

// Models an old database that finishes a write after its caller requests cancellation.
private actor DelayedStore: EvidenceStore {
    private var gate: CheckedContinuation<Void, Never>?
    var waiting: Bool { gate != nil }
    private(set) var sawCancellation = false
    private(set) var rows = Set<UUID>()

    func record(_ observation: Observation, history: String) async throws {
        await withCheckedContinuation { gate = $0 }
        sawCancellation = Task.isCancelled
        rows.insert(observation.id)
    }
    func finishWrite() {
        gate?.resume()
        gate = nil
    }
    func answer(_ question: Question, history: String) async throws -> Answer {
        try Answer(text: "\(rows.count) frames", finding: .unknown)
    }
    func forget(history: String) async throws -> Int {
        defer { rows.removeAll() }
        return rows.count
    }
}

struct IndependentBridgeTests {
    @Test func replacedStoreMustNotConfirmTheOldStoresDelayedWrite() async throws {
        var limits = BridgeLimits(labels: labels)
        limits.firstRetry = .milliseconds(30)
        limits.maxRetry = .milliseconds(80)
        let (old, replacement) = (DelayedStore(), FakeStore())
        let phone = PhoneBridge(pairID: pairA, limits: limits)
        let mac = MacBridge(pairID: pairA, limits: limits, store: old)
        let links = Pipe.pair()
        let phoneLoop = Task { await phone.run(on: links.phone) }
        let macLoop = Task { await mac.run(on: links.mac) }
        defer {
            links.phone.close()
            links.mac.close()
            phoneLoop.cancel()
            macLoop.cancel()
        }
        await mac.setAccepting([.observations, .questions])
        try await until { await phone.status.phase == .ready }
        try await phone.setSharing([.observations, .questions])
        let frame = try observation(at: Date.now.timeIntervalSince1970)
        try await phone.share(frame)
        try await until { await old.waiting }
        await mac.replaceStore(with: replacement)
        await old.finishWrite()
        try await until { await phone.status.lastRecorded == frame.id }
        #expect(await old.sawCancellation)
        #expect(await old.rows.contains(frame.id))
        let activeRows = await replacement.frames
        #expect(activeRows == [frame.id], "The phone confirmed a write absent from the active store.")
        let answer = try await phone.ask(Question("Where is the cup?"))
        #expect(answer.text == "1 frames")
        #expect(await phone.status.recorded == 1)
        await phone.end()
        await mac.end()
    }

    @Test func cancelledRevokeStillRetriesAfterDeadlineAndStopsAtConfirmation() throws {
        var sim = Simulation(seed: 804)
        try sim.share([.observations])
        let revoke = UUID()
        sim.loss = 1
        let before = sim.sent.count
        _ = try sim.phone.setSharing([], id: revoke, at: sim.now)
        sim.run(10)
        sim.phone.cancel(revoke)
        sim.run(8100)
        #expect(sim.phone.status.active.isEmpty)
        #expect(sim.mac.status.active == [.observations])
        #expect(sim.results[revoke] == [.failure(.cancelled)])
        #expect(throws: BridgeError.notShared(.observations)) { try sim.observe() }
        sim.loss = 0
        sim.run(5200)
        #expect(sim.mac.status.active.isEmpty)
        let retries = try sim.sent.dropFirst(before).compactMap { data -> Request? in
            guard case .request(let request) = try Frame.decoded(data).message else { return nil }
            return request
        }
        #expect(retries.count > 1)
        #expect(Set(retries.map(\.sequence)).count == 1)
        #expect(retries.allSatisfy { $0.body == .consent([]) })
        #expect(retries.last?.id != revoke)
        let confirmed = sim.sent.count
        sim.run(20000)
        #expect(sim.sent.count == confirmed)
        #expect(sim.results[revoke] == [.failure(.cancelled)])
        #expect(sim.jobs.isEmpty)
    }
}
