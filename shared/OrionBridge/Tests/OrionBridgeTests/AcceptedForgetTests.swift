import Foundation
import Testing
@testable import OrionBridge

/// A forget the Mac has acknowledged, when the session that sent it ends first.
struct AcceptedForgetTests {
    enum Ending: CaseIterable { case linkDropped, linkReplaced, phoneEnded, macEnded, approvalExpired }

    private func finish(_ sim: inout Simulation, _ ending: Ending) {
        switch ending {
        case .linkDropped: sim.drop()
        case .linkReplaced: sim.connect()
        case .phoneEnded: sim.phone.end(); sim.run(20); sim.drop()
        case .macEnded: sim.mac.end(at: sim.macNow); sim.run(20); sim.drop()
        case .approvalExpired: sim.drop(); sim.run(25_000)
        }
    }

    /// The owner taps Forget and closes the screen while the Mac is still storing a frame.
    @Test(arguments: Ending.allCases, [true, false])
    func `it still erases what the Mac was storing`(ending: Ending, waiting: Bool) throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        let frame = waiting ? try sim.observe() : nil
        sim.run(30)
        let forget = try sim.forget()
        sim.run(30)
        #expect(sim.mac.outstanding == (waiting ? 2 : 1))
        finish(&sim, ending)
        sim.run(3000)
        #expect(sim.ranIDs == [frame, forget].compactMap(\.self))
        #expect(sim.mac.outstanding == 0)
        // Ending the Mac still cancels the frame. It must not cancel a forget that is already running.
        #expect(sim.cancelled == (ending == .macEnded && waiting ? 1 : 0))
        sim.run(31_000)
        #expect(sim.mac.remembered == 0)
    }

    /// The app makes a new phone session for each check, and its sequence numbers start again at 1.
    @Test func `it runs before a new phone session and blocks none of its requests`() throws {
        var sim = Simulation()
        try sim.share()
        for _ in 0..<10 { try sim.observe(); sim.run(50) }
        sim.jobs = []
        sim.storeDelay = 300
        let stored = try sim.observe()
        sim.run(30)
        let old = try sim.forget()
        sim.run(30)
        sim.drop()
        sim.phone = PhoneSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels), seed: 2)
        try sim.share()
        let newer = try sim.observe()
        sim.run(2000)
        #expect(sim.ranIDs == [stored, old, newer])
        #expect(sim.phone.status.lastRecorded == newer)
        let last = try sim.forget()
        sim.run(1000)
        #expect(sim.ranIDs == [stored, old, newer, last])
        #expect(try sim.results[last]?.map { try $0.get() } == [.forgotten(1)])
        #expect(sim.results[old] == nil)
    }

    @Test func `the same phone asking again gets the first result`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        try sim.observe()
        sim.run(30)
        let forget = try sim.forget()
        sim.run(30)
        sim.connect()
        sim.run(700)  // Both store calls take 600 ms. The next retry would come about 2 s after the last.
        #expect(sim.ranIDs.count { $0 == forget } == 1)
        #expect(try sim.results[forget]?.map { try $0.get() } == [.forgotten(1)])
    }

    /// Sequence numbers from two sessions cannot be compared, so neither forget replaces the other.
    @Test func `an old session's forget never replaces one from a new session`() throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        let (now, first, second) = (Moment.now, UUID(), UUID())
        func send(_ message: Message, from session: UUID) throws {
            mac.receive(try Frame(session: session, message: message).encoded(), at: now)
        }
        mac.setAccepting([.observations])
        mac.attach(at: now)
        try send(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations]), from: first)
        let old = Request(id: UUID(), sequence: 9, sentAt: now.wall - 2, body: .forget)
        try send(.request(old), from: first)
        let running = try #require(mac.poll(at: now).start)

        mac.attach(at: now)
        try send(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations]), from: second)
        let new = Request(id: UUID(), sequence: 1, sentAt: now.wall - 1, body: .forget)
        try send(.request(new), from: second)
        mac.finish(running, .success(.forgotten(1)), at: now)
        #expect(mac.poll(at: now).start?.request.id == new.id)
    }

    @Test func `a session that ends takes its frames and questions with it`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        let first = try sim.observe()
        sim.run(30)
        try sim.observe()
        try sim.ask()
        sim.run(30)
        #expect(sim.mac.outstanding == 3)
        sim.phone.end()
        sim.run(20)
        sim.drop()
        sim.run(3000)
        #expect(sim.ranIDs == [first])
        #expect(sim.mac.outstanding == 0)
    }
}
