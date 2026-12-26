import Foundation
import Testing
@testable import OrionBridge

struct SessionTests {
    @Test func `nothing is shared until both people opt in`() throws {
        var sim = Simulation()
        sim.connect()
        sim.run(100)
        #expect(sim.phone.status.phase == .ready)
        #expect(throws: BridgeError.notShared(.observations)) { try sim.observe() }
        #expect(throws: BridgeError.notShared(.questions)) { try sim.ask() }

        // The phone opts in and the Mac has not.
        let choice = UUID()
        #expect(try sim.phone.setSharing([.observations, .questions], id: choice, at: sim.now))
        sim.run(100)
        #expect(try sim.results[choice]?.first?.get() == .sharing([]))
        #expect(throws: BridgeError.notShared(.observations)) { try sim.observe() }

        // The Mac accepts one scope. The phone's earlier choice covers only that one.
        sim.mac.setAccepting([.questions])
        sim.run(100)
        #expect(sim.phone.status.active == [.questions])
        #expect(throws: BridgeError.notShared(.observations)) { try sim.observe() }
        try sim.ask()
        sim.run(100)
        #expect(sim.ran.count == 1)
        #expect(sim.sent("observe") == 0)
    }

    @Test func `the Mac's acceptance alone never starts sharing`() throws {
        var sim = Simulation()
        sim.mac.setAccepting([.observations, .questions])
        sim.connect()
        sim.run(100)
        #expect(sim.phone.status.active.isEmpty)
        #expect(throws: BridgeError.notShared(.observations)) { try sim.observe() }
    }

    @Test func `the Mac refuses a phone that ignores consent`() throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        let session = UUID()
        func deliver(_ message: Message) throws -> [Message] {
            mac.receive(try Frame(session: session, message: message).encoded(), at: .now)
            return try mac.poll(at: .now).frames.map { try Frame.decoded($0).message }
        }
        mac.attach(at: .now)
        let frame = try observation(at: 100)
        let request = Request(id: frame.id, sequence: 1, sentAt: 100, body: .observe(frame))
        #expect(try deliver(.request(request)).isEmpty)  // No greeting yet.
        #expect(try deliver(.hello(pair: PairIdentity(pairA).proof, scopes: [])) == [.welcome(scopes: [], window: 4)])
        #expect(try deliver(.request(request)) == [.fault(frame.id, .notPermitted)])
        mac.setAccepting([.observations])
        #expect(try deliver(.request(request)).last == .fault(frame.id, .notPermitted))
    }

    @Test func `ask, acknowledge and answer keep their own IDs`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 40
        let asked = try (1...4).map { try sim.ask("Question \($0)") }
        #expect(throws: BridgeError.tooManyPending) { try sim.ask() }
        sim.run(400)
        for (index, id) in asked.enumerated() {
            guard case .answer(let answer) = try sim.results[id]?.first?.get() else { Issue.record("No answer"); return }
            #expect(answer.text == "Question \(index + 1)")
        }
        #expect(sim.sent("ask") == 4)
    }

    @Test func `only live frames captured after opt-in leave the phone`() throws {
        var sim = Simulation()
        let before = sim.now.wall
        try sim.share()
        #expect(throws: BridgeError.notLive) { try sim.phone.share(observation(at: before), at: sim.now) }
        #expect(throws: BridgeError.notLive) { try sim.phone.share(observation(at: sim.now.wall + 1), at: sim.now) }
        #expect(throws: BridgeError.unsupportedLabel) {
            try sim.phone.share(observation(at: sim.now.wall, [object("person")]), at: sim.now)
        }
        let captured = sim.now.wall
        sim.run(10_500)
        #expect(throws: BridgeError.notLive) { try sim.phone.share(observation(at: captured), at: sim.now) }

        // Turning sharing off and on again must not release frames from the gap.
        _ = try sim.phone.setSharing([.questions], id: UUID(), at: sim.now)
        let gap = sim.now.wall
        sim.run(50)
        _ = try sim.phone.setSharing([.observations], id: UUID(), at: sim.now)
        sim.run(50)
        #expect(throws: BridgeError.notLive) { try sim.phone.share(observation(at: gap), at: sim.now) }
        #expect(sim.sent("observe") == 0)
        try sim.observe()
        sim.run(100)
        #expect(sim.phone.status.recorded == 1)
    }

    @Test func `the Mac checks age, vocabulary and IDs for itself`() throws {
        var sim = Simulation()
        try sim.share()
        var mac = sim.mac
        let session = try Frame.decoded(sim.sent[0]).session
        func reply(_ frame: Observation, id: UUID? = nil, sent: TimeInterval) throws -> Message? {
            let request = Request(id: id ?? frame.id, sequence: 99, sentAt: sent, body: .observe(frame))
            mac.receive(try Frame(session: session, message: .request(request)).encoded(), at: .now)
            return try mac.poll(at: .now).frames.map { try Frame.decoded($0).message }.last
        }
        for sent in [99.0, 111] {
            let frame = try observation(at: 100)
            #expect(try reply(frame, sent: sent) == .fault(frame.id, .stale))
        }
        let person = try observation(at: 100, [object("person")])
        #expect(try reply(person, sent: 100) == .fault(person.id, .invalid))
        let other = UUID()
        #expect(try reply(observation(at: 100), id: other, sent: 100) == .fault(other, .invalid))
    }

    @Test func `a slow channel keeps the newest frames and recovers`() throws {
        var sim = Simulation()
        try sim.share()
        sim.writable = false
        let ids = try (0..<20).map { _ in
            sim.run(50)
            return try sim.observe()
        }
        #expect(sim.sent("observe") == 0)
        #expect(sim.phone.status.dropped == 18)
        sim.writable = true
        sim.run(200)
        #expect(sim.ranIDs == Array(ids.suffix(2)))
        #expect(sim.phone.status.lastRecorded == ids.last)
    }

    @Test func `a slow Mac sees at most two frames at once`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        for _ in 0..<10 { try sim.observe() }
        sim.run(50)
        #expect(sim.sent("observe") == 2)
        // A question still gets a slot.
        let question = try sim.ask()
        sim.run(2500)
        #expect(sim.results[question]?.count == 1)
        #expect(sim.phone.status.recorded + sim.phone.status.dropped == 10)
    }

    @Test func `a repeated request runs once and gets the same result`() throws {
        var sim = Simulation()
        try sim.share()
        let id = try sim.ask()
        sim.run(100)
        let request = try #require(sim.sent.last)
        sim.mac.receive(request, at: sim.macNow)
        let again = try sim.mac.poll(at: sim.macNow).frames.map { try Frame.decoded($0).message }
        #expect(again.count == 1)
        if case .result(id, .answer) = again.first {} else { Issue.record("Expected the saved result") }
        #expect(sim.ran.count == 1)

        // The same ID with other content is refused.
        let changed = String(decoding: request, as: UTF8.self).replacing("the cup", with: "the book")
        sim.mac.receive(Data(changed.utf8), at: sim.macNow)
        #expect(try sim.mac.poll(at: sim.macNow).frames.map { try Frame.decoded($0).message } == [.fault(id, .conflict)])
    }

    @Test func `remembered requests are limited and never block erasure`() throws {
        var limits = BridgeLimits(labels: labels)
        limits.remembered = 3
        var sim = Simulation(limits: limits)
        try sim.share()
        for _ in 0..<3 { try sim.observe(); sim.run(50) }
        let frame = try sim.observe()
        sim.run(100)
        #expect(sim.ran.count == 3)
        #expect(!sim.ranIDs.contains(frame))
        let erased = try sim.forget()
        sim.run(100)
        #expect(try sim.results[erased]?.first?.get() == .forgotten(1))
        // Room returns once the remembered requests expire.
        sim.run(31_000)
        try sim.observe()
        sim.run(100)
        #expect(sim.phone.status.lastRecorded == sim.ranIDs.last)
        #expect(sim.ran.count == 5)
    }

    @Test func `a typed question survives a reconnect and runs once`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 100
        let question = try sim.ask()
        let frame = try sim.observe()
        sim.run(30)
        sim.drop()
        sim.run(1000)
        #expect(sim.phone.status.phase == .reconnecting)
        #expect(throws: BridgeError.notConnected) { try sim.observe() }
        sim.connect()
        sim.run(500)
        #expect(sim.phone.status.active == [.observations, .questions])
        #expect(try sim.results[question]?.map { try $0.get() }.count == 1)
        #expect(sim.ran.count { $0.scope == .questions } == 1)
        // The waiting frame was live before the gap, so it is not replayed after it.
        #expect(!sim.ranIDs.contains(frame))
    }

    @Test func `permission ends when the reconnect grace period does`() throws {
        var sim = Simulation()
        try sim.share()
        sim.drop()
        sim.run(20_100)
        #expect(sim.phone.status.phase == .idle)
        sim.connect()
        sim.run(100)
        #expect(sim.phone.status.requested.isEmpty)
        #expect(sim.phone.status.active.isEmpty)
        #expect(throws: BridgeError.notConnected) {
            sim.drop()
            _ = try sim.phone.setSharing([.questions], id: UUID(), at: sim.now)
        }
    }

    @Test func `turning sharing off while disconnected holds after reconnecting`() throws {
        var sim = Simulation()
        try sim.share()
        sim.drop()
        _ = try sim.phone.setSharing([], id: UUID(), at: sim.now)
        sim.connect()
        sim.run(200)
        #expect(sim.phone.status.active.isEmpty)
        #expect(sim.mac.status.offered.isEmpty)
    }

    @Test func `turning sharing off drops waiting work at once`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 500
        for _ in 0..<4 { try sim.observe() }
        let question = try sim.ask()
        sim.run(20)
        _ = try sim.phone.setSharing([], id: UUID(), at: sim.now)
        sim.run(5)
        #expect(sim.results[question]?.first == .failure(.notShared(.questions)))
        #expect(sim.phone.status.active.isEmpty)
        let sent = sim.sent("observe")
        sim.run(2000)
        #expect(sim.sent("observe") == sent)
        #expect(sim.ran.count == 1)  // Only the job the Mac had already started.
    }

    @Test func `cancelling the wait for a revoke still tells the Mac`() throws {
        var sim = Simulation()
        try sim.share()
        sim.writable = false
        let choice = UUID()
        _ = try sim.phone.setSharing([], id: choice, at: sim.now)
        sim.phone.cancel(choice)
        sim.run(100)
        #expect(sim.results[choice] == [.failure(.cancelled)])
        sim.writable = true
        sim.run(1000)
        #expect(sim.mac.status.offered.isEmpty)
        #expect(sim.results[choice]?.count == 1)
    }

    @Test func `a settled choice sends nothing more, and an unaccepted one asks slowly`() throws {
        var sim = Simulation()
        try sim.share()
        sim.run(60_000)
        #expect(sim.sent("consent") == 1)

        sim = Simulation()
        sim.connect()
        sim.run(50)
        _ = try sim.phone.setSharing([.observations], id: UUID(), at: sim.now)
        sim.run(60_000)
        #expect((10...13).contains(sim.sent("consent")))
        #expect(sim.results.count == 1)
        #expect(sim.phone.status.active.isEmpty)
        #expect(sim.mac.status.active.isEmpty)
    }

    @Test func `the Mac owner can withdraw acceptance`() throws {
        var sim = Simulation()
        try sim.share()
        sim.mac.setAccepting([])
        sim.run(50)
        #expect(sim.phone.status.active.isEmpty)
        #expect(sim.phone.status.requested == [.observations, .questions])
        #expect(throws: BridgeError.notShared(.questions)) { try sim.ask() }
    }

    @Test func `an old greeting cannot restore a withdrawn permission`() throws {
        var sim = Simulation()
        try sim.share()
        sim.drop()
        sim.connect()  // This greeting carries both scopes.
        sim.run(50)
        let greeting = try #require(sim.sent.last { String(decoding: $0, as: UTF8.self).contains("hello") })
        _ = try sim.phone.setSharing([], id: UUID(), at: sim.now)
        sim.run(50)
        sim.mac.receive(greeting, at: sim.macNow)
        #expect(sim.mac.status.offered.isEmpty)
    }

    @Test func `forget wins over frames that were waiting or arrive late`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 200
        try sim.observe()
        let waiting = try sim.observe()
        sim.run(20)
        let late = try sim.observe()
        let forgotten = try sim.forget()
        // Without the bridge's order check this frame would arrive after the erasure.
        let lateRequest = try Request(id: late, sequence: 4, sentAt: sim.now.wall,
                                      body: .observe(observation(at: sim.now.wall, id: late)))
        sim.run(100)
        let session = try Frame.decoded(sim.sent[0]).session
        sim.mac.receive(try Frame(session: session, message: .request(lateRequest)).encoded(), at: sim.macNow)
        sim.run(1000)
        #expect(try sim.results[forgotten]?.first?.get() == .forgotten(1))
        #expect(!sim.ranIDs.contains(waiting))
        #expect(!sim.ranIDs.contains(late))
        #expect(sim.ran.last == .forget)
        // New frames work, and a repeated forget does not erase them.
        try sim.observe()
        sim.run(500)
        let request = try #require(sim.sent.last { String(decoding: $0, as: UTF8.self).contains("\"forget\"") })
        sim.mac.receive(request, at: sim.macNow)
        sim.run(500)
        #expect(sim.ran.count { $0 == .forget } == 1)
    }

    @Test func `a frame captured before forget can never be shared after it`() throws {
        var sim = Simulation()
        try sim.share()
        let captured = sim.now.wall
        sim.run(100)
        let forgotten = try sim.forget()
        sim.run(100)
        #expect(try sim.results[forgotten]?.first?.get() == .forgotten(1))
        #expect(throws: BridgeError.notLive) { try sim.phone.share(observation(at: captured), at: sim.now) }
        sim.run(500)
        #expect(sim.ran == [.forget])
        // Frames captured after the erasure still work.
        let fresh = try sim.observe()
        sim.run(100)
        #expect(sim.ranIDs.last == fresh)
    }

    @Test func `a replacement link never carries frames from the old one`() throws {
        var sim = Simulation()
        try sim.share()
        sim.writable = false
        let waiting = try sim.observe()
        sim.connect()  // The old channel never reported that it closed.
        sim.writable = true
        sim.run(100)
        #expect(sim.sent("observe") == 0)
        #expect(!sim.ranIDs.contains(waiting))
        #expect(sim.phone.status.dropped == 1)
        // The owner's choice carries over and new frames flow.
        try sim.observe()
        sim.run(100)
        #expect(sim.phone.status.recorded == 1)
    }

    @Test func `the Mac's acceptance ends when the reconnect grace period does`() throws {
        var sim = Simulation()
        try sim.share()
        sim.drop()
        sim.run(19_900)
        #expect(sim.mac.status.accepting == [.observations, .questions])
        // Nothing but the session's own timer runs from here.
        sim.run(200)
        #expect(sim.mac.status.accepting.isEmpty)
    }

    @Test func `the Mac's acceptance expires without a timer, and an unanswered link does not extend it`() throws {
        var sim = Simulation()
        try sim.share()
        func later(_ seconds: Int) -> Moment {
            Moment(instant: sim.macNow.instant + .seconds(seconds), wall: sim.macNow.wall + Double(seconds))
        }
        let greeting = try Frame(session: UUID(), message: .hello(pair: PairIdentity(pairA).proof,
                                                                scopes: [.observations])).encoded()
        // The session asks for one wake, at the deadline.
        var lost = sim.mac
        lost.detach(at: sim.macNow)
        #expect(lost.poll(at: later(19)).wake == later(20).instant)
        // If that wake never comes, the next greeting still finds the choice gone.
        lost.attach(at: later(19))
        lost.receive(greeting, at: later(21))
        #expect(lost.status.phase == .ready)
        #expect(lost.status.accepting.isEmpty && lost.status.active.isEmpty)
        // The paired phone's greeting inside the period keeps it.
        var back = sim.mac
        back.detach(at: sim.macNow)
        back.attach(at: later(19))
        back.receive(greeting, at: later(19))
        #expect(back.poll(at: later(60)).wake == nil)
        #expect(back.status.active == [.observations])
        // A phone that ends the session starts the same period.
        var ended = sim.mac
        let session = try Frame.decoded(sim.sent[0]).session
        ended.receive(try Frame(session: session, message: .bye).encoded(), at: sim.macNow)
        _ = ended.poll(at: later(20))
        #expect(ended.status.accepting.isEmpty)
    }

    @Test func `the Mac refuses a frame captured before a forget it received`() throws {
        var sim = Simulation()
        try sim.share()
        let captured = sim.now.wall
        sim.run(100)
        try sim.forget()
        sim.run(100)
        // A faulty phone sends the old frame with a new sequence number.
        let old = try observation(at: captured)
        let request = Request(id: old.id, sequence: 99, sentAt: sim.now.wall, body: .observe(old))
        let session = try Frame.decoded(sim.sent[0]).session
        sim.mac.receive(try Frame(session: session, message: .request(request)).encoded(), at: sim.macNow)
        #expect(try sim.mac.poll(at: sim.macNow).frames.map { try Frame.decoded($0).message } == [.fault(old.id, .stale)])
    }

    @Test func `forget works without any sharing permission`() throws {
        var sim = Simulation()
        sim.connect()
        sim.run(50)
        let id = try sim.forget()
        sim.run(100)
        #expect(try sim.results[id]?.first?.get() == .forgotten(1))
    }

    @Test func `timeouts are explicit`() throws {
        var sim = Simulation()
        try sim.share()
        sim.loss = 1
        let id = try sim.ask()
        sim.run(11_900)
        #expect(sim.results[id] == nil)
        #expect((6...12).contains(sim.sent("ask")))  // Backoff, not a flood.
        sim.run(200)
        #expect(sim.results[id] == [.failure(.timedOut)])
    }

    @Test func `a failing store reports unavailable and can recover`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeFails = true
        let failed = try sim.ask()
        sim.run(13_000)
        #expect(sim.results[failed] == [.failure(.rejected(.unavailable))])
        let recovered = try sim.ask()
        sim.run(100)
        sim.storeFails = false
        sim.run(3000)
        #expect(try sim.results[recovered]?.first?.get() != nil)
    }

    @Test func `a stuck store is cancelled and jobs never overlap`() throws {
        var sim = Simulation()  // The simulation traps if two jobs overlap.
        try sim.share()
        sim.storeDelay = 5500
        let id = try sim.ask()
        sim.run(13_000)
        #expect(sim.cancelled >= 1)
        #expect(sim.results[id] == [.failure(.rejected(.unavailable))])
    }

    @Test func `an older Mac app gets only the greeting`() throws {
        var sim = Simulation()
        sim.connect()
        sim.loss = 1
        sim.run(9000)
        #expect(sim.phone.status.phase == .refused(.noResponse))
        #expect(!sim.sent.isEmpty)
        #expect(sim.sent.allSatisfy { String(decoding: $0, as: UTF8.self).contains("\"type\":\"hello\"") })
    }

    @Test func `another pair is refused`() {
        var sim = Simulation(phonePair: pairB)
        sim.mac.setAccepting([.observations, .questions])
        sim.connect()
        sim.run(200)
        #expect(sim.phone.status.phase == .refused(.pairMismatch))
        #expect(sim.mac.status.phase == .refused(.pairMismatch))
    }

    @Test func retiredVersionMismatchCannotRefuseANewPhone() throws {
        let pair = PairIdentity(pairA)
        var mac = MacSession(pair: pair, limits: BridgeLimits(labels: labels))
        let now = Moment.now
        let prior = UUID()
        let fresh = UUID()
        let hello = Message.hello(pair: pair.proof, scopes: [])
        mac.attach(at: now)
        mac.receive(try Frame(session: prior, message: hello).encoded(), at: now)
        try #require(mac.status.phase == .ready)
        _ = mac.poll(at: now)
        mac.detach(at: now)
        mac.attach(at: now)
        let late = #"ORB1{"v":2,"session":"\#(prior)","type":"greeting"}"#
        mac.receive(Data(late.utf8), at: now)
        #expect(mac.poll(at: now).frames.isEmpty)
        #expect(mac.status.phase == .waiting)
        mac.receive(try Frame(session: fresh, message: hello).encoded(), at: now)
        let replies = try mac.poll(at: now).frames.map(Frame.decoded)
        #expect(replies.map(\.session) == [fresh])
        #expect(mac.status.phase == .ready)
    }

    @Test func `another protocol version is refused`() throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        mac.attach(at: .now)
        let session = UUID()
        mac.receive(Data("ORB1{\"v\":2,\"session\":\"\(session)\",\"type\":\"greeting\"}".utf8), at: .now)
        let frames = try mac.poll(at: .now).frames.map(Frame.decoded)
        #expect(frames == [Frame(session: session, message: .refuse(.unsupportedVersion))])
    }

    @Test func `ending on either side stops everything`() throws {
        var sim = Simulation()
        try sim.share()
        sim.loss = 1
        let id = try sim.ask()
        sim.run(20)
        sim.loss = 0
        sim.phone.end()
        sim.run(50)
        #expect(sim.results[id] == [.failure(.disconnected)])
        #expect(sim.phone.status.requested.isEmpty)
        #expect(sim.mac.status.offered.isEmpty)

        try sim.share()
        sim.mac.end(at: sim.macNow)
        sim.run(50)
        #expect(sim.phone.status.phase == .refused(.endedByMac))
        #expect(sim.mac.status.accepting.isEmpty)
    }

    /// Random loss, repeats, reordering, disconnects, permission changes and erasure.
    @Test(arguments: 1...150) func `invariants hold on a bad channel`(seed: Int) async throws {
        var (sim, asked, shared) = try await offPool {
            var sim = Simulation(seed: UInt64(seed))
            sim.mac.setAccepting([.observations, .questions])
            sim.connect()
            sim.loss = Double.random(in: 0...0.4, using: &sim.random)
            sim.repeats = 0.3
            sim.jitter = 400
            var asked: [UUID] = []
            var shared: Set<UUID> = []
            for _ in 0..<150 {
                sim.run(5 * Int.random(in: 1...60, using: &sim.random))
                switch Int.random(in: 0..<20, using: &sim.random) {
                case 0..<8: if let id = try? sim.observe() { shared.insert(id) }
                case 8..<13: if let id = try? sim.ask() { asked.append(id) }
                case 13: if let id = try? sim.forget() { asked.append(id) }
                case 14: sim.drop()
                case 15, 16: if !sim.connected { sim.connect() }
                case 17: _ = try? sim.phone.setSharing([], id: UUID(), at: sim.now)
                default: _ = try? sim.phone.setSharing([.observations, .questions], id: UUID(), at: sim.now)
                }
            }
            if !sim.connected { sim.connect() }
            sim.run(15_000)
            return (sim, asked, shared)
        }
        // Each accepted request finishes exactly once, and nothing runs twice.
        #expect(asked.allSatisfy { sim.results[$0]?.count == 1 })
        // A forget discards remembered answers, so only a question retried across one may run again.
        var finished: Set<UUID> = []
        for (id, body) in zip(sim.ranIDs, sim.ran) {
            #expect(finished.insert(id).inserted, "Ran twice: \(body)")
            if body == .forget {
                finished = finished.filter { old in sim.ran[sim.ranIDs.firstIndex(of: old)!].scope != .questions }
            }
        }
        // Nothing captured before an erasure is stored after it.
        for (index, job) in sim.jobs.enumerated() where job.body == .forget {
            for later in sim.jobs[index...] {
                if case .observe(let frame) = later.body { #expect(frame.capturedAt >= job.sentAt) }
            }
        }
        #expect(Set(sim.ranIDs).isSubset(of: shared.union(asked)))
        #expect(sim.phone.status.recorded + sim.phone.status.dropped == shared.count)
        // Neither side keeps a timer once all work and duplicate memory have expired.
        sim = try await offPool { [sim] in
            var sim = sim
            sim.run(31_000)
            return sim
        }
        #expect(sim.phone.poll(at: sim.now, writable: true).wake == nil)
        #expect(sim.mac.poll(at: sim.macNow).wake == nil)
    }
}
