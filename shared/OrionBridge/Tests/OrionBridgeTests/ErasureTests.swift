import Foundation
import Testing
@testable import OrionBridge

/// A forget must hold for this pair however the session ends, and must not block newer frames.
struct ErasureTests {
    enum Loss: CaseIterable { case reconnect, replacedLink, expiredGrace, phoneEnded, macEnded }

    /// Sends a frame straight to the Mac under the current session, as a faulty phone could.
    private func inject(_ frame: Observation, sequence: Int = 99, into sim: inout Simulation) throws -> MacSession.Output {
        let session = try #require(try sim.sent.last.map { try Frame.decoded($0).session })
        let request = Request(id: frame.id, sequence: sequence, sentAt: sim.now.wall, body: .observe(frame))
        sim.mac.receive(try Frame(session: session, message: .request(request)).encoded(), at: sim.macNow)
        return sim.mac.poll(at: sim.macNow)
    }

    @Test(arguments: Loss.allCases) func `an erased frame stays erased and newer frames work`(loss: Loss) throws {
        var sim = Simulation()
        try sim.share()
        let first = try sim.observe()
        let captured = sim.now.wall
        sim.run(100)
        let erased = try sim.forget()
        sim.run(100)
        #expect(try sim.results[erased]?.first?.get() == .forgotten(1))

        switch loss {
        case .reconnect: sim.drop(); sim.connect(); sim.run(100)
        case .replacedLink: sim.connect(); sim.run(100)
        case .expiredGrace: sim.drop(); sim.run(20_100); try sim.share()
        case .phoneEnded: sim.phone.end(); sim.run(50); try sim.share()
        case .macEnded: sim.mac.end(at: sim.macNow); sim.run(50); try sim.share()
        }
        sim.run(100)
        #expect(sim.mac.status.active.contains(.observations))

        // The erased frame under its own ID and a new one. A long delay makes it stale by age as well,
        // so the faulty phone also claims an old send time.
        for id in [first, UUID()] {
            let old = try observation(at: captured, id: id)
            #expect(throws: BridgeError.notLive) { try sim.phone.share(old, at: sim.now) }
            let session = try #require(try sim.sent.last.map { try Frame.decoded($0).session })
            let request = Request(id: id, sequence: 99, sentAt: captured + 1, body: .observe(old))
            sim.mac.receive(try Frame(session: session, message: .request(request)).encoded(), at: sim.macNow)
            #expect(sim.mac.poll(at: sim.macNow).start == nil)
        }
        #expect(sim.ran.count == 2)

        let fresh = try sim.observe()
        sim.run(100)
        #expect(sim.phone.status.lastRecorded == fresh)
        #expect(sim.ranIDs == [first, erased, fresh])
    }

    @Test func `the boundary holds while a forget waits to be retried`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        let first = try sim.observe()
        let captured = sim.now.wall
        sim.run(20)
        let erased = try sim.forget()
        sim.run(20)
        sim.drop()  // The Mac received the forget and lost it before it ran.
        sim.connect()
        // The phone's greeting arrives. Its retried forget has not.
        sim.run(5)
        let old = try observation(at: captured)
        #expect(try inject(old, into: &sim).frames.contains {
            try Frame.decoded($0).message == .fault(old.id, .stale)
        })
        sim.run(1000)
        #expect(sim.ranIDs == [first, erased])
        #expect(try sim.results[erased]?.first?.get() == .forgotten(1))
        let fresh = try sim.observe()
        sim.run(400)
        #expect(sim.phone.status.lastRecorded == fresh)
    }

    @Test func `a phone clock that moves back cannot reopen the boundary`() throws {
        var sim = Simulation()
        try sim.share()
        sim.run(100)
        let captured = sim.now.wall
        sim.run(1000)
        try sim.forget()
        sim.run(100)
        sim.clockShift = -5
        _ = try sim.phone.setSharing([], id: UUID(), at: sim.now)
        sim.run(50)
        _ = try sim.phone.setSharing([.observations], id: UUID(), at: sim.now)
        sim.run(6000)
        let old = try observation(at: captured)
        #expect(throws: BridgeError.notLive) { try sim.phone.share(old, at: sim.now) }
        #expect(try inject(old, into: &sim).start == nil)
        // Once the corrected clock passes the erasure, new frames work.
        let fresh = try sim.observe()
        sim.run(100)
        #expect(sim.phone.status.lastRecorded == fresh)
    }

    @Test(arguments: [true, false]) func `a clock that moves back before forget does not spare the last frame`(reachedMac: Bool) throws {
        var sim = Simulation()
        try sim.share()
        sim.run(5000)
        let old = try observation(at: sim.now.wall)
        sim.writable = reachedMac
        try sim.phone.share(old, at: sim.now)
        sim.run(100)
        sim.writable = true
        sim.clockShift = -3
        try sim.forget()
        sim.run(4000)  // The corrected clock has passed the capture time again.
        let jobs = sim.jobs.count
        #expect(throws: BridgeError.notLive) { try sim.phone.share(old, at: sim.now) }
        #expect(try inject(old, into: &sim).start == nil)
        // A frame captured now is newer than the forget on every clock.
        let fresh = try sim.observe()
        sim.run(100)
        #expect(sim.phone.status.lastRecorded == fresh)
        #expect(sim.jobs.count == jobs + 1)
    }
}
