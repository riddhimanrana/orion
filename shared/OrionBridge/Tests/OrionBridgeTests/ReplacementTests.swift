import Foundation
import Testing
@testable import OrionBridge

/// Work the old store had not confirmed when the Mac owner swapped it. The simulation stops if two jobs overlap.
struct ReplacementTests {
    @Test func `a late result from the old store confirms nothing and the phone retries`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        let frame = try sim.observe()
        let question = try sim.ask()
        sim.run(50)
        sim.mac.replaceStore()
        sim.run(260)
        #expect(sim.ranIDs == [frame])  // The old call finished.
        #expect(sim.cancelled == 1)
        #expect(sim.phone.status.recorded == 0 && sim.mac.status.recorded == 0)
        sim.run(1500)
        #expect(sim.ranIDs.count { $0 == frame } == 2)
        #expect(sim.phone.status.lastRecorded == frame)
        #expect(sim.phone.status.recorded == 1 && sim.mac.status.recorded == 1)
        #expect(sim.phone.status.dropped == 0)
        #expect(sim.results[question]?.count == 1)
    }

    @Test func `an interrupted forget runs again before newer frames`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        let forget = try sim.forget()
        sim.run(50)
        let newer = try sim.observe()
        sim.run(50)
        sim.mac.replaceStore()
        sim.run(2000)
        #expect(sim.ranIDs == [forget, forget, newer])
        #expect(try sim.results[forget]?.map { try $0.get() } == [.forgotten(1)])
        #expect(sim.phone.status.lastRecorded == newer)
    }

    @Test func `results remembered from the old store are not repeated`() throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        let session = UUID()
        let now = Moment.now
        mac.setAccepting([.observations, .questions])
        mac.attach(at: now)
        func deliver(_ message: Message) throws -> MacSession.Output {
            mac.receive(try Frame(session: session, message: message).encoded(), at: now)
            return mac.poll(at: now)
        }
        _ = try deliver(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations, .questions]))
        let frame = try observation(at: 100)
        let request = Request(id: frame.id, sequence: 1, sentAt: 100, body: .observe(frame))
        let first = try #require(try deliver(.request(request)).start)
        mac.finish(first, .success(.recorded), at: now)
        #expect(try deliver(.request(request)).start == nil)
        mac.replaceStore()
        #expect(try deliver(.request(request)).start?.request == request)

        // The erasure boundary is not a result, so it stays.
        let forget = Request(id: UUID(), sequence: 2, sentAt: 101, body: .forget)
        _ = try deliver(.request(forget))
        mac.replaceStore()
        let old = try observation(at: 100.5)
        let output = try deliver(.request(Request(id: old.id, sequence: 3, sentAt: 101, body: .observe(old))))
        #expect(try output.frames.map { try Frame.decoded($0).message }.contains(.fault(old.id, .stale)))
    }

    @Test func `replacing again or after a timeout never repeats work`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 6000
        let forget = try sim.forget()
        sim.run(100)
        sim.mac.replaceStore()
        sim.mac.replaceStore()
        sim.run(5800)
        #expect(sim.ran.isEmpty && sim.cancelled == 1)
        sim.storeDelay = 5
        sim.run(1000)
        #expect(sim.ranIDs == [forget, forget])
        #expect(try sim.results[forget]?.map { try $0.get() } == [.forgotten(1)])
    }
}
