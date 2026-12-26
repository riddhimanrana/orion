import Foundation
import Testing
@testable import OrionBridge

/// Rules that hold where one session ends and another begins, and replies that no longer fit. Each test
/// drives one side directly, because an honest peer would hide most of these cases.
struct SessionBoundaryTests {
    private let limits = BridgeLimits(labels: labels)
    private let both: Set<SharingScope> = [.observations, .questions]
    private let start = Moment(instant: .now, wall: Simulation.wall)
    private func after(_ milliseconds: Int) -> Moment {
        Moment(instant: start.instant + .milliseconds(milliseconds), wall: start.wall + Double(milliseconds) / 1000)
    }

    // MARK: The Mac, with a scripted phone

    private struct Mac {
        var side: MacSession
        var session = UUID()
        mutating func deliver(_ message: Message, at now: Moment) throws {
            side.receive(try Frame(session: session, message: message).encoded(), at: now)
        }
        mutating func send(_ body: Request.Body, _ sequence: Int, id: UUID = UUID(), at now: Moment) throws {
            try deliver(.request(Request(id: id, sequence: sequence, sentAt: now.wall, body: body)), at: now)
        }
        /// Messages the Mac sent since the last call, and the store call it started.
        mutating func poll(at now: Moment) throws -> (sent: [Frame], job: MacSession.Job?) {
            let output = side.poll(at: now)
            return (try output.frames.map(Frame.decoded), output.start)
        }
        mutating func greet(at now: Moment) throws {
            session = UUID()
            side.attach(at: now)
            try deliver(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations, .questions]), at: now)
        }
    }

    private func mac() throws -> Mac {
        var mac = Mac(side: MacSession(pair: PairIdentity(pairA), limits: limits))
        mac.side.setAccepting(both)
        try mac.greet(at: start)
        _ = try mac.poll(at: start)
        return mac
    }

    /// A relaunched phone counts from one again. What the Mac finished for the old one must not refuse it.
    @Test func `a restarted phone can forget after a long earlier session`() throws {
        var mac = try mac()
        try mac.send(.forget, 50, at: start)
        mac.side.finish(try #require(try mac.poll(at: start).job), .success(.forgotten(3)), at: start)
        let frame = try observation(at: start.wall + 0.5)
        try mac.send(.observe(frame), 51, id: frame.id, at: after(600))
        mac.side.finish(try #require(try mac.poll(at: after(600)).job), .success(.recorded), at: after(600))
        mac.side.detach(at: after(700))

        try mac.greet(at: after(800))
        let id = UUID()
        try mac.send(.forget, 1, id: id, at: after(900))
        #expect(try mac.poll(at: after(900)).job?.request.id == id)
    }

    /// The question was waiting at the Mac when the link dropped, so the reset removed it.
    @Test func `a question that was still waiting runs when the phone asks again`() throws {
        var mac = try mac()
        let (running, waiting) = (UUID(), UUID())
        try mac.send(.ask(Question("First?")), 1, id: running, at: start)
        try mac.send(.ask(Question("Second?")), 2, id: waiting, at: start)
        let first = try #require(try mac.poll(at: start).job)
        mac.side.detach(at: after(10))
        try mac.greet(at: after(20))
        try mac.send(.ask(Question("Second?")), 2, id: waiting, at: after(30))
        mac.side.finish(first, .success(.answer(try answer())), at: after(40))
        #expect(try mac.poll(at: after(40)).job?.request.id == waiting)
    }

    /// The store call outlives its session. Only a session that asked again may hear how it ended.
    @Test(arguments: [true, false], [true, false])
    func `a late store result goes only to a session that asked for it`(works: Bool, asksAgain: Bool) throws {
        var mac = try mac()
        let id = UUID()
        try mac.send(.ask(Question("Where?")), 1, id: id, at: start)
        let job = try #require(try mac.poll(at: start).job)
        mac.side.detach(at: after(10))
        try mac.greet(at: after(20))
        if asksAgain { try mac.send(.ask(Question("Where?")), 1, id: id, at: after(30)) }
        _ = try mac.poll(at: after(30))
        let reply = Reply.answer(try answer())
        mac.side.finish(job, works ? .success(reply) : .failure(.unavailable), at: after(40))
        let expected: Message = works ? .result(id, reply) : .fault(id, .unavailable)
        #expect(try mac.poll(at: after(40)).sent == (asksAgain ? [Frame(session: mac.session, message: expected)] : []))
    }

    @Test func `an answer that finishes after questions are withdrawn is not sent`() throws {
        var mac = try mac()
        try mac.send(.ask(Question("Where?")), 1, at: start)
        let job = try #require(try mac.poll(at: start).job)
        mac.side.setAccepting([.observations])
        _ = try mac.poll(at: start)
        mac.side.finish(job, .success(.answer(try answer("On the left."))), at: after(10))
        #expect(try mac.poll(at: after(10)).sent.isEmpty)
    }

    /// The phone's off message can overtake an older on message.
    @Test func `an older sharing choice cannot replace a newer one`() throws {
        var mac = try mac()
        try mac.send(.consent([]), 5, at: start)
        try mac.send(.consent(both), 4, at: start)
        #expect(mac.side.status.active.isEmpty)
    }

    /// The question overtook the message that turned questions off, and it was still waiting when that arrived.
    @Test func `a withdrawal that arrives late still stops what is waiting`() throws {
        var mac = try mac()
        try mac.send(.forget, 1, at: start)
        let running = try #require(try mac.poll(at: start).job)
        try mac.send(.ask(Question("Where?")), 3, at: start)
        try mac.send(.consent([.observations]), 2, at: after(10))
        #expect(mac.side.outstanding == 1)
        mac.side.finish(running, .success(.forgotten(0)), at: after(20))
        #expect(try mac.poll(at: after(20)).job == nil)
    }

    @Test func `a stranger's greeting does not disturb a session`() throws {
        var mac = try mac()
        let stranger = try Frame(session: UUID(), message: .hello(pair: PairIdentity(pairB).proof, scopes: both)).encoded()
        mac.side.receive(stranger, at: start)
        #expect(try mac.poll(at: start).sent.isEmpty)
        #expect(mac.side.status.phase == .ready)
    }

    /// An answer remembered for a retry can quote what a later forget erased.
    @Test func `a retried question after forget never gets the answer from before it`() throws {
        var mac = try mac()
        let id = UUID()
        try mac.send(.ask(Question("Where?")), 1, id: id, at: start)
        mac.side.finish(try #require(try mac.poll(at: start).job), .success(.answer(try answer("On the left."))), at: start)
        try mac.send(.forget, 2, at: after(10))
        mac.side.finish(try #require(try mac.poll(at: after(10)).job), .success(.forgotten(1)), at: after(20))
        _ = try mac.poll(at: after(20))
        try mac.send(.ask(Question("Where?")), 1, id: id, at: after(30))
        #expect(try mac.poll(at: after(30)).sent.map(\.message) == [.fault(id, .stale)])
    }

    /// A phone clock that moved back sends an earlier time with its second forget.
    @Test func `a second forget cannot lower the cutoff`() throws {
        var mac = try mac()
        try mac.send(.forget, 1, at: after(5000))
        mac.side.finish(try #require(try mac.poll(at: after(5000)).job), .success(.forgotten(1)), at: after(5000))
        try mac.deliver(.request(Request(id: UUID(), sequence: 2, sentAt: start.wall, body: .forget)), at: after(5100))
        mac.side.finish(try #require(try mac.poll(at: after(5100)).job), .success(.forgotten(0)), at: after(5100))
        _ = try mac.poll(at: after(5100))
        let erased = try observation(at: start.wall + 3)
        try mac.send(.observe(erased), 3, id: erased.id, at: after(5200))
        #expect(try mac.poll(at: after(5200)).sent.map(\.message) == [.fault(erased.id, .stale)])
    }

    /// The owner ends a session and approves again before any phone returns.
    @Test func `a new approval after ending does not inherit the old time limit`() throws {
        var mac = try mac()
        mac.side.end(at: after(10))
        mac.side.setAccepting(both)
        #expect(mac.side.poll(at: after(20)).wake == nil)
        _ = try mac.poll(at: after(60_000))
        #expect(mac.side.status.accepting == both)
    }

    /// The forget was asked again on a new channel, and older packets follow it there.
    @Test(arguments: [true, false]) func `sequence order refuses older work after a forget`(reconnected: Bool) throws {
        var mac = try mac()
        let id = UUID()
        try mac.send(.forget, 9, id: id, at: start)
        _ = try mac.poll(at: start)
        if reconnected {
            mac.side.detach(at: after(10))
            try mac.greet(at: after(20))
            try mac.send(.forget, 9, id: id, at: after(30))
            _ = try mac.poll(at: after(30))
        }
        // Its capture time alone would pass.
        let frame = try observation(at: after(40).wall)
        try mac.send(.observe(frame), 8, id: frame.id, at: after(50))
        let question = UUID()
        try mac.send(.ask(Question("Where?")), 7, id: question, at: after(50))
        #expect(try mac.poll(at: after(50)).sent.map(\.message) == [.fault(frame.id, .stale), .fault(question, .stale)])
    }

    /// Knowing the channel is not enough. Only the session that proved the pair may change, ask or erase anything.
    @Test(arguments: [true, false]) func `a session that never greeted the Mac is ignored`(whileReady: Bool) throws {
        var mac = whileReady ? try mac() : Mac(side: MacSession(pair: PairIdentity(pairA), limits: limits))
        if !whileReady { mac.side.setAccepting(both); mac.side.attach(at: start) }
        let before = mac.side.status
        mac.session = UUID()
        try mac.send(.forget, 1, at: after(10))
        try mac.send(.ask(Question("Where?")), 2, at: after(10))
        try mac.send(.consent([]), 3, at: after(10))
        try mac.deliver(.bye, at: after(10))
        let output = try mac.poll(at: after(10))
        #expect(output.sent.isEmpty && output.job == nil)
        #expect(mac.side.status == before && mac.side.outstanding == 0)
    }

    /// The first session keeps the channel, even against another one that knows the pair.
    @Test func `a second session's greeting gets no reply and changes nothing`() throws {
        var mac = try mac()
        mac.session = UUID()
        try mac.deliver(.hello(pair: PairIdentity(pairA).proof, scopes: []), at: after(10))
        #expect(try mac.poll(at: after(10)).sent.isEmpty)
        #expect(mac.side.status.phase == .ready && mac.side.status.offered == both)
    }

    @Test func `another protocol version cannot disturb a session, and is final on a new channel`() throws {
        let other = UUID()
        let packet = Data("ORB1{\"v\":2,\"session\":\"\(other)\",\"type\":\"greeting\"}".utf8)
        var mac = try mac()
        mac.side.receive(packet, at: after(10))
        #expect(try mac.poll(at: after(10)).sent.isEmpty)
        #expect(mac.side.status.phase == .ready)

        mac.side.attach(at: after(20))
        mac.side.receive(packet, at: after(30))
        #expect(try mac.poll(at: after(30)).sent == [Frame(session: other, message: .refuse(.unsupportedVersion))])
        #expect(mac.side.status.phase == .refused(.unsupportedVersion))
    }

    enum Closed: CaseIterable { case neverOpened, dropped, ended, refused }

    /// A packet can still be on its way when the channel closes. Only a new channel may start a session.
    @Test(arguments: Closed.allCases) func `a greeting without an open channel starts nothing`(closed: Closed) throws {
        var mac = closed == .neverOpened ? Mac(side: MacSession(pair: PairIdentity(pairA), limits: limits)) : try mac()
        switch closed {
        case .neverOpened: break
        case .dropped: mac.side.detach(at: after(10))
        case .ended: mac.side.end(at: after(10))
        case .refused:
            mac.side.attach(at: after(10))
            mac.session = UUID()
            try mac.deliver(.hello(pair: PairIdentity(pairB).proof, scopes: both), at: after(10))
        }
        _ = try mac.poll(at: after(10))
        let before = mac.side.status
        mac.session = UUID()
        try mac.deliver(.hello(pair: PairIdentity(pairA).proof, scopes: both), at: after(20))
        try mac.send(.forget, 1, at: after(20))
        let output = try mac.poll(at: after(20))
        #expect(output.sent.isEmpty && output.job == nil)
        #expect(mac.side.status == before)
    }

    /// The store was already working when the owner ended the session, and it finishes later.
    @Test func `a store result that arrives after ending is not counted or remembered`() throws {
        let frame = try observation(at: start.wall)
        let work: [(Request.Body, UUID, Reply)] = try [
            (.observe(frame), frame.id, .recorded), (.ask(Question("Where?")), UUID(), .answer(answer())),
        ]
        for (body, id, reply) in work {
            var mac = try mac()
            try mac.send(body, 1, id: id, at: start)
            let job = try #require(try mac.poll(at: start).job)
            mac.side.end(at: after(10))
            #expect(mac.side.poll(at: after(10)).cancelRunning)
            mac.side.finish(job, .success(reply), at: after(20))
            #expect(mac.side.remembered == 0 && mac.side.outstanding == 0)
            #expect(mac.side.status == MacBridgeStatus())
        }
    }

    /// A relaunched phone counts from one, so an earlier session's frames must not make its forget look old.
    @Test func `a repeated forget is not refused because of an earlier session's frames`() throws {
        var mac = try mac()
        let frame = try observation(at: start.wall)
        try mac.send(.observe(frame), 50, id: frame.id, at: start)
        mac.side.finish(try #require(try mac.poll(at: start).job), .success(.recorded), at: start)
        mac.side.detach(at: after(10))
        try mac.greet(at: after(20))
        let id = UUID()
        try mac.send(.forget, 1, id: id, at: after(30))
        mac.side.finish(try #require(try mac.poll(at: after(30)).job), .success(.forgotten(1)), at: after(40))
        _ = try mac.poll(at: after(40))  // This reply is lost.
        mac.side.replaceStore()
        try mac.send(.forget, 1, id: id, at: after(600))
        #expect(try mac.poll(at: after(600)).job?.request.id == id)
    }

    /// Without this the phone would repeat a request the Mac has every half second instead of every two.
    @Test func `a copy of a request that is still running is acknowledged and not run again`() throws {
        var mac = try mac()
        let id = UUID()
        try mac.send(.ask(Question("Where?")), 1, id: id, at: start)
        _ = try mac.poll(at: start)
        try mac.send(.ask(Question("Where?")), 1, id: id, at: after(500))
        let output = try mac.poll(at: after(500))
        #expect(output.sent.map(\.message) == [.ack(id)] && output.job == nil)
        #expect(mac.side.outstanding == 1)
    }

    @Test func `the Mac owner repeating a choice sends nothing`() throws {
        var mac = try mac()
        mac.side.setAccepting(both)
        #expect(try mac.poll(at: after(10)).sent.isEmpty)
    }

    // MARK: The phone, with a scripted Mac

    private struct Phone {
        var side: PhoneSession
        var session = UUID()
        mutating func deliver(_ message: Message, at now: Moment) throws {
            side.receive(try Frame(session: session, message: message).encoded(), at: now)
        }
        mutating func poll(at now: Moment) throws -> (sent: [Request], finished: [UUID]) {
            let output = side.poll(at: now, writable: true)
            var sent: [Request] = []
            for frame in try output.frames.map(Frame.decoded) {
                session = frame.session
                if case .request(let request) = frame.message { sent.append(request) }
            }
            return (sent, output.finished.map(\.id))
        }
        mutating func join(window: Int = 4, accepted: Set<SharingScope> = [], at now: Moment) throws {
            side.attach(at: now)
            _ = try poll(at: now)
            try deliver(.welcome(scopes: accepted, window: window), at: now)
        }
        mutating func consent(_ scopes: Set<SharingScope>, accepted: Set<SharingScope>, at now: Moment) throws {
            let id = UUID()
            _ = try side.setSharing(scopes, id: id, at: now)
            _ = try poll(at: now)
            try deliver(.result(id, .sharing(accepted)), at: now)
            _ = try poll(at: now)
        }
    }

    private func phone(window: Int = 4) throws -> Phone {
        var phone = Phone(side: PhoneSession(pair: PairIdentity(pairA), limits: limits, seed: 1))
        try phone.join(window: window, at: start)
        try phone.consent(both, accepted: both, at: start)
        return phone
    }

    @Test func `the Mac cannot turn on what the owner did not`() throws {
        var phone = Phone(side: PhoneSession(pair: PairIdentity(pairA), limits: limits, seed: 1))
        try phone.join(at: start)
        try phone.consent([.questions], accepted: both, at: start)
        #expect(phone.side.status.active == [.questions])
        try phone.deliver(.scopes(both), at: start)
        #expect(phone.side.status.active == [.questions])
    }

    /// Late packets from the session before this one, on the same phone object.
    @Test func `messages for an earlier session change nothing`() throws {
        var phone = try phone()
        let old = phone.session
        let question = UUID()
        try phone.side.ask(Question("Where?"), id: question, at: start)
        _ = try phone.poll(at: start)
        phone.side.detach(at: after(10))
        try phone.join(accepted: both, at: after(20))
        #expect(phone.session != old)
        for message: Message in [.result(question, .answer(try answer())), .fault(question, .invalid), .scopes([]), .bye] {
            phone.side.receive(try Frame(session: old, message: message).encoded(), at: after(30))
        }
        #expect(phone.side.outstanding == 1)
        #expect(phone.side.status.phase == .ready && phone.side.status.active == both)
        #expect(try phone.poll(at: after(30)).finished.isEmpty)
    }

    /// Nothing may look shared while the phone does not know what the Mac accepts.
    @Test func `nothing is active between two connections`() throws {
        var phone = try phone()
        phone.side.detach(at: after(10))
        #expect(phone.side.status.phase == .reconnecting && phone.side.status.active.isEmpty)
        var replaced = try self.phone()
        replaced.side.attach(at: after(10))
        #expect(replaced.side.status.phase == .connecting && replaced.side.status.active.isEmpty)
    }

    @Test func `a reply of the wrong kind does not finish a request`() throws {
        var phone = try phone()
        let id = UUID()
        try phone.side.forget(id: id, at: after(10))
        _ = try phone.poll(at: after(10))
        for reply: Reply in [.recorded, .sharing(both), .answer(try answer())] {
            try phone.deliver(.result(id, reply), at: after(20))
        }
        #expect(try phone.poll(at: after(20)).finished.isEmpty)
        try phone.deliver(.result(id, .forgotten(2)), at: after(30))
        #expect(try phone.poll(at: after(30)).finished == [id])
    }

    @Test func `a refusal or a second welcome cannot change a session that is ready`() throws {
        var phone = try phone(window: 1)
        try phone.deliver(.refuse(.pairMismatch), at: start)
        #expect(phone.side.status.phase == .ready)
        try phone.deliver(.welcome(scopes: [], window: 4), at: start)
        #expect(phone.side.status.active == both)
    }

    /// The Mac's window is advice within the phone's own limits.
    @Test(arguments: [(-5, 1), (0, 1), (1, 1), (3, 3), (1000, 4)])
    func `the phone bounds the window the Mac offers`(offered: Int, expected: Int) throws {
        var phone = try phone(window: offered)
        for _ in 0..<4 { try phone.side.ask(Question("Where?"), id: UUID(), at: start) }
        try phone.side.share(observation(at: after(10).wall), at: after(10))
        #expect(try phone.poll(at: after(10)).sent.count == expected)
    }

    @Test func `at most two frames are on their way at once`() throws {
        var phone = try phone()
        var sent = 0
        for step in 1...6 {
            try phone.side.share(observation(at: after(step * 10).wall), at: after(step * 10))
            sent += try phone.poll(at: after(step * 10)).sent.count
        }
        #expect(sent == 2)
    }

    @Test func `withdrawing on the Mac drops what still waits on the phone`() throws {
        var phone = try phone(window: 1)
        let (sent, waiting) = (UUID(), UUID())
        try phone.side.ask(Question("First?"), id: sent, at: start)
        try phone.side.ask(Question("Second?"), id: waiting, at: start)
        try phone.side.share(observation(at: after(10).wall), at: after(10))
        _ = try phone.poll(at: after(10))
        try phone.deliver(.scopes([]), at: after(20))
        #expect(phone.side.outstanding == 0)
        #expect(Set(try phone.poll(at: after(20)).finished) == [sent, waiting])
    }

    /// The Mac refused one request for lack of permission, perhaps before its own notice arrives.
    @Test func `one permission refusal stops that kind only`() throws {
        var phone = try phone()
        let frame = try observation(at: after(10).wall)
        try phone.side.share(frame, at: after(10))
        _ = try phone.poll(at: after(10))
        try phone.deliver(.fault(frame.id, .notPermitted), at: after(20))
        #expect(phone.side.status.active == [.questions])
        #expect(throws: BridgeError.notShared(.observations)) {
            try phone.side.share(observation(at: after(30).wall), at: after(30))
        }
    }

    @Test func `sharing one frame twice is one request`() throws {
        var phone = try phone()
        let frame = try observation(at: after(10).wall)
        try phone.side.share(frame, at: after(10))
        try phone.side.share(frame, at: after(10))
        #expect(phone.side.outstanding == 1)
    }

    @Test func `a second forget waits for the first`() throws {
        var phone = try phone()
        try phone.side.forget(id: UUID(), at: after(10))
        #expect(throws: BridgeError.tooManyPending) { try phone.side.forget(id: UUID(), at: after(20)) }
        #expect(phone.side.outstanding == 1)
    }

    /// An acknowledged request is not lost, so the phone waits longer before it asks again.
    @Test func `an acknowledged request is not repeated at once`() throws {
        var phone = try phone()
        let id = UUID()
        try phone.side.ask(Question("Where?"), id: id, at: start)
        _ = try phone.poll(at: start)
        try phone.deliver(.ack(id), at: after(100))
        #expect(try phone.poll(at: after(1500)).sent.isEmpty)
        #expect(try phone.poll(at: after(2100)).sent.map(\.id) == [id])
    }

    @Test(arguments: [true, false]) func `a frame that has not left never leaves after`(forget: Bool) throws {
        var phone = try phone()
        try phone.side.share(observation(at: after(10).wall), at: after(10))
        let id = UUID()
        if forget {
            try phone.side.forget(id: id, at: after(20))
        } else {
            _ = try phone.side.setSharing([.questions], id: id, at: after(20))
        }
        #expect(try phone.poll(at: after(20)).sent.map(\.id) == [id])
        try phone.deliver(.result(id, forget ? .forgotten(0) : .sharing([.questions])), at: after(30))
        #expect(try phone.poll(at: after(40)).sent.isEmpty)  // Well before the frame's own deadline.
    }

    @Test func `a newer choice replaces one that is still waiting`() throws {
        var phone = try phone()
        let (older, newer) = (UUID(), UUID())
        _ = try phone.side.setSharing([], id: older, at: after(10))
        _ = try phone.side.setSharing([.questions], id: newer, at: after(10))
        let output = try phone.poll(at: after(10))
        #expect(output.finished == [older] && output.sent.map(\.id) == [newer])
    }

    @Test func `a phone clock that moved back cannot lower its own cutoff`() throws {
        var phone = try phone()
        let first = UUID()
        try phone.side.forget(id: first, at: after(5000))
        _ = try phone.poll(at: after(5000))
        try phone.deliver(.result(first, .forgotten(0)), at: after(5000))
        // The next forget is later, but the wall clock says otherwise.
        let back = Moment(instant: after(5100).instant, wall: after(1000).wall)
        try phone.side.forget(id: UUID(), at: back)
        #expect(try phone.poll(at: back).sent.first?.sentAt == after(5000).wall)
        #expect(throws: BridgeError.notLive) {
            try phone.side.share(observation(at: after(3000).wall), at: Moment(instant: after(5200).instant, wall: after(3100).wall))
        }
    }

    @Test func `nothing is active before the Mac welcomes the phone`() throws {
        var phone = try phone()
        phone.side.attach(at: after(10))
        _ = try phone.poll(at: after(10))
        try phone.deliver(.scopes(both), at: after(20))
        #expect(phone.side.status.active.isEmpty)
    }

    /// The Mac took the choice but accepts less, so the phone asks again. A new number would make the Mac
    /// refuse everything sent since.
    @Test func `repeating a choice keeps its number`() throws {
        var phone = Phone(side: PhoneSession(pair: PairIdentity(pairA), limits: limits, seed: 1))
        try phone.join(at: start)
        let id = UUID()
        _ = try phone.side.setSharing(both, id: id, at: start)
        let choice = try #require(try phone.poll(at: start).sent.first)
        try phone.deliver(.result(id, .sharing([.questions])), at: start)
        _ = try phone.poll(at: start)
        let question = UUID()
        try phone.side.ask(Question("Where?"), id: question, at: after(10))
        _ = try phone.poll(at: after(10))
        try phone.deliver(.result(question, .answer(try answer())), at: after(20))
        let repeated = try phone.poll(at: after(6000)).sent
        #expect(repeated.map(\.body) == [.consent(both)] && repeated.first?.sequence == choice.sequence)
    }

    /// iOS can suspend the app, so no timer runs during the gap.
    @Test(arguments: [(19_999, true), (20_000, false)])
    func `the owner's choice expires during a gap in which nothing ran`(gap: Int, kept: Bool) throws {
        var phone = try phone()
        phone.side.detach(at: start)
        try phone.join(accepted: both, at: after(gap))
        #expect(phone.side.status.phase == .ready)
        #expect(phone.side.status.requested == (kept ? both : []))
        #expect(phone.side.status.active == (kept ? both : []))
    }

    /// The handshake limit is shorter than the reconnect limit and must not end the wait for a reconnect.
    @Test func `losing the channel during the greeting keeps the choice for the whole grace period`() throws {
        var phone = try phone()
        phone.side.attach(at: after(10))
        _ = try phone.poll(at: after(10))
        phone.side.detach(at: after(20))
        for time in [20, 1000, 9000, 20_019] {
            #expect(phone.side.poll(at: after(time), writable: true).frames.isEmpty)
            #expect(phone.side.status.phase == .reconnecting && phone.side.status.requested == both)
        }
        _ = try phone.poll(at: after(20_020))
        #expect(phone.side.status.phase == .idle && phone.side.status.requested.isEmpty)
    }

    enum Stage: CaseIterable { case idle, connecting, ready, reconnecting }

    /// Ends in each phase, with a choice the Mac has not confirmed. The channel can report its close afterwards.
    @Test(arguments: Stage.allCases) func `ending leaves nothing to send, wait for or show`(stage: Stage) throws {
        var phone = Phone(side: PhoneSession(pair: PairIdentity(pairA), limits: limits, seed: 1))
        if stage != .idle {
            phone = try self.phone()
            _ = try phone.side.setSharing([.questions], id: UUID(), at: start)
            _ = try phone.poll(at: start)
        }
        if stage == .reconnecting { phone.side.detach(at: after(10)) }
        if stage == .connecting { phone.side.attach(at: after(10)); _ = try phone.poll(at: after(10)) }
        phone.side.end()
        phone.side.detach(at: after(20))
        #expect(phone.side.status == PhoneBridgeStatus())
        let output = phone.side.poll(at: after(20), writable: true)
        let messages = try output.frames.map { try Frame.decoded($0).message }
        #expect(messages == (stage == .connecting || stage == .ready ? [.bye] : []))
        #expect(output.wake == nil)

        // The next connection starts without the old choice.
        try phone.join(accepted: both, at: after(1000))
        #expect(phone.side.status.active.isEmpty)
        for time in stride(from: 1000, through: 20_000, by: 1000) { #expect(try phone.poll(at: after(time)).sent.isEmpty) }
    }

    @Test(arguments: Stage.allCases) func `nothing can be asked or forgotten without a connection`(stage: Stage) throws {
        var phone = stage == .idle ? Phone(side: PhoneSession(pair: PairIdentity(pairA), limits: limits, seed: 1)) : try phone()
        if stage == .reconnecting { phone.side.detach(at: after(10)) }
        if stage == .connecting { phone.side.attach(at: after(10)) }
        if stage == .ready { try phone.deliver(.bye, at: after(10)) }  // Ready until the Mac ended it.
        #expect(throws: BridgeError.notConnected) { try phone.side.ask(Question("Where?"), id: UUID(), at: after(20)) }
        #expect(throws: BridgeError.notConnected) { try phone.side.forget(id: UUID(), at: after(20)) }
        #expect(throws: BridgeError.notConnected) { try phone.side.share(observation(at: after(20).wall), at: after(20)) }
        #expect(phone.side.outstanding == 0)
    }

    /// Requests sent on the old channel count again on the new one, where the Mac may allow fewer.
    @Test func `repeated questions respect the new channel's window`() throws {
        var phone = try phone()
        for _ in 0..<3 { try phone.side.ask(Question("Where?"), id: UUID(), at: start) }
        #expect(try phone.poll(at: start).sent.count == 3)
        phone.side.detach(at: after(10))
        try phone.join(window: 1, accepted: both, at: after(20))
        let first = try phone.poll(at: after(20)).sent
        #expect(first.count == 1)
        try phone.deliver(.result(try #require(first.first).id, .answer(try answer())), at: after(30))
        #expect(try phone.poll(at: after(30)).sent.count == 1)
    }

    @Test func `every frame the Mac did not confirm counts as dropped once`() throws {
        var phone = try phone()
        for index in 1...4 { try phone.side.share(observation(at: after(index).wall), at: after(index)) }
        #expect(phone.side.outstanding == 2 && phone.side.status.dropped == 2)  // Replaced by newer ones.
        let sent = try phone.poll(at: after(5)).sent
        try phone.deliver(.fault(try #require(sent.first).id, .stale), at: after(6))
        #expect(phone.side.status.dropped == 3)
        _ = try phone.poll(at: after(4100))  // No reply in time.
        #expect(phone.side.outstanding == 0 && phone.side.status.dropped == 4)
        try phone.side.share(observation(at: after(4200).wall), at: after(4200))
        phone.side.detach(at: after(4300))
        #expect(phone.side.outstanding == 0 && phone.side.status.dropped == 5)
        #expect(phone.side.status.recorded == 0)
    }

    @Test func `ending finishes every request once`() throws {
        var phone = try phone()
        let ids = [UUID(), UUID()]
        for id in ids { try phone.side.ask(Question("Where?"), id: id, at: start) }
        phone.side.end()
        #expect(phone.side.outstanding == 0)
        #expect(try phone.poll(at: after(10)).finished == ids)
        #expect(try phone.poll(at: after(20_000)).finished.isEmpty)
    }

    @Test func `a full channel is tried again soon`() throws {
        var phone = try phone()
        try phone.side.ask(Question("Where?"), id: UUID(), at: start)
        let output = phone.side.poll(at: start, writable: false)
        #expect(output.frames.isEmpty)
        #expect(try #require(output.wake) <= after(50).instant)
    }
}
