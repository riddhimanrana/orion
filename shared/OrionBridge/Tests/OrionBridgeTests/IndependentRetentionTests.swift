import Foundation
import Testing
@testable import OrionBridge

/// The lead's independent check of 034d426, unchanged.
struct IndependentRetentionTests {
    @Test func staleFrameAfterReconnect() throws {
        var sim = Simulation()
        try sim.share()
        let captured = sim.now.wall
        sim.run(100)
        let erased = try sim.forget()
        sim.run(100)
        try #require(try sim.results[erased]?.first?.get() == .forgotten(1))
        sim.drop()
        sim.connect()
        sim.run(100)
        try #require(sim.mac.status.active.contains(.observations))
        let old = try observation(at: captured)
        #expect(throws: BridgeError.notLive) { try sim.phone.share(old, at: sim.now) }
        let sent = try sim.sent.map { try Frame.decoded($0) }
        let session = try #require(sent.last?.session)
        let request = Request(id: old.id, sequence: 99, sentAt: sim.now.wall, body: .observe(old))
        sim.mac.receive(try Frame(session: session, message: .request(request)).encoded(), at: sim.macNow)
        let response = sim.mac.poll(at: sim.macNow)
        let replies = try response.frames.map { try Frame.decoded($0).message }
        #expect(replies == [.fault(old.id, .stale)])
        #expect(response.start == nil)
    }
}
