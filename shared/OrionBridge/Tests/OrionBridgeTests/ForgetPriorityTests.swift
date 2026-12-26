import Foundation
import Testing
@testable import OrionBridge

/// Forget must not wait for questions the phone has already given up. All cases use the virtual clock.
struct ForgetPriorityTests {
    @Test func `forget does not wait behind abandoned questions`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 2500
        try sim.observe()
        sim.run(2600)
        let asked = try (0..<4).map { _ in try sim.ask() }
        sim.run(100)
        #expect(sim.mac.outstanding == 4)  // One is running and three wait.
        let id = try sim.forget()
        sim.run(8000)
        #expect(sim.results[id] == [.success(.forgotten(1))])
        for question in asked { #expect(sim.results[question] == [.failure(.superseded)]) }
        // Only the question that was already running may finish.
        #expect(sim.ranIDs.filter(asked.contains) == [asked[0]])
        #expect(sim.mac.outstanding == 0 && sim.phone.outstanding == 0)
    }

    /// An older phone does not tell the Mac when it cancels a question, so it can fill the queue honestly.
    @Test func `a full queue of cancelled questions cannot refuse forget`() throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        let now = Moment(instant: .now, wall: Simulation.wall)
        let session = UUID()
        func deliver(_ message: Message) throws { mac.receive(try Frame(session: session, message: message).encoded(), at: now) }
        mac.setAccepting([.questions])
        mac.attach(at: now)
        try deliver(.hello(pair: PairIdentity(pairA).proof, scopes: [.questions]))
        var running: MacSession.Job?
        for sequence in 1...12 {
            try deliver(.request(Request(id: UUID(), sequence: sequence, sentAt: now.wall, body: .ask(Question("Where?")))))
            if sequence == 1 { running = mac.poll(at: now).start }
        }
        #expect(mac.outstanding == 9)
        let forget = Request(id: UUID(), sequence: 13, sentAt: now.wall, body: .forget)
        try deliver(.request(forget))
        #expect(mac.outstanding == 2)  // The running question and the forget.
        mac.finish(try #require(running), .success(.answer(try answer())), at: now)
        #expect(mac.poll(at: now).start?.request == forget)
    }

    @Test func `cancelling many questions leaves room for forget`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 4000
        try sim.observe()
        sim.run(4100)
        for _ in 0..<12 {
            let id = try sim.ask()
            sim.run(20)
            sim.phone.cancel(id)
        }
        #expect(sim.mac.outstanding <= 2)
        let id = try sim.forget()
        sim.run(30)
        #expect(sim.mac.outstanding == 2)  // The running question and the forget.
        sim.run(8500)
        #expect(sim.results[id] == [.success(.forgotten(1))])
    }

    @Test func `a question asked after forget still runs, once and after it`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 1000
        let before = try (0..<3).map { _ in try sim.ask() }
        sim.run(100)
        let id = try sim.forget()
        let after = try sim.ask("Where is it now?")
        sim.run(6000)
        #expect(sim.ranIDs == [before[0], id, after])
        #expect(sim.results[after]?.count == 1)
        #expect(sim.mac.status.answered == 2)
    }

    /// The channel delivers a question asked after the forget before the forget itself.
    @Test func `a newer question that overtook forget is kept`() throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        let now = Moment(instant: .now, wall: Simulation.wall)
        let session = UUID()
        func deliver(_ message: Message) throws { mac.receive(try Frame(session: session, message: message).encoded(), at: now) }
        mac.setAccepting([.questions])
        mac.attach(at: now)
        try deliver(.hello(pair: PairIdentity(pairA).proof, scopes: [.questions]))
        let ids = (0..<4).map { _ in UUID() }
        for (id, sequence) in zip(ids, [1, 2, 4]) {
            try deliver(.request(Request(id: id, sequence: sequence, sentAt: now.wall, body: .ask(Question("Where?")))))
        }
        let running = try #require(mac.poll(at: now).start)
        try deliver(.request(Request(id: ids[3], sequence: 3, sentAt: now.wall, body: .forget)))
        var (job, ran) = (Optional(running), [UUID]())
        while let current = job {
            ran.append(current.request.id)
            let reply: Reply = current.request.body == .forget ? .forgotten(0) : .answer(try answer())
            mac.finish(current, .success(reply), at: now)
            job = mac.poll(at: now).start
        }
        #expect(ran == [ids[0], ids[2], ids[3]])  // The second question is gone. The newer one stays.
    }

    /// A phone that ignores its own limits still cannot grow the queue with forgets.
    @Test func `forgets themselves stay limited`() throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        let now = Moment(instant: .now, wall: Simulation.wall)
        let session = UUID()
        func deliver(_ message: Message) throws { mac.receive(try Frame(session: session, message: message).encoded(), at: now) }
        mac.attach(at: now)
        try deliver(.hello(pair: PairIdentity(pairA).proof, scopes: []))
        for sequence in 1...100 {
            try deliver(.request(Request(id: UUID(), sequence: sequence, sentAt: now.wall, body: .forget)))
        }
        #expect(mac.outstanding == 8)
    }
}
