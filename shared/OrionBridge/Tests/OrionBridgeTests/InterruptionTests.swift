import Foundation
import Testing
@testable import OrionBridge

/// Work that is interrupted, half finished or answered late, on the virtual clock.
struct InterruptionTests {
    /// The channel keeps order here. Only the store fails for a moment.
    @Test func `a forget that failed once never erases a frame confirmed after it`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeFails = true
        let forget = try sim.forget()
        sim.run(100)
        sim.storeFails = false
        let newer = try sim.observe()
        sim.run(3000)
        #expect(sim.phone.status.lastRecorded == newer)
        #expect(sim.results[forget]?.count == 1)
        #expect(sim.ranIDs == [forget, forget, newer])
    }

    /// The owner cancelled the first forget and made another. The first one takes a slower path.
    @Test(arguments: [true, false]) func `a late older forget runs only if the newer one failed`(newerWorks: Bool) throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        let (now, session) = (Moment.now, UUID())
        func send(_ message: Message) throws {
            mac.receive(try Frame(session: session, message: message).encoded(), at: now)
        }
        mac.setAccepting([.observations])
        mac.attach(at: now)
        try send(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations]))
        let older = Request(id: UUID(), sequence: 1, sentAt: now.wall - 2, body: .forget)
        let newer = Request(id: UUID(), sequence: 2, sentAt: now.wall - 1, body: .forget)
        try send(.request(newer))
        mac.finish(try #require(mac.poll(at: now).start), newerWorks ? .success(.forgotten(1)) : .failure(.unavailable), at: now)
        let frame = try observation(at: now.wall)
        try send(.request(Request(id: frame.id, sequence: 3, sentAt: now.wall, body: .observe(frame))))
        mac.finish(try #require(mac.poll(at: now).start), .success(.recorded), at: now)
        _ = mac.poll(at: now)
        try send(.request(older))
        let output = mac.poll(at: now)
        #expect(output.start?.request.id == (newerWorks ? nil : older.id))
        let reply = try Frame.decoded(#require(output.frames.first)).message
        #expect(reply == (newerWorks ? .fault(older.id, .stale) : .ack(older.id)))
    }

    /// Order holds here, but the buffer is full, so the phone's "off" is replaced by "on" before it can leave.
    @Test func `a frame waiting on the Mac does not survive off and on again`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        let storing = try sim.observe()
        sim.run(20)
        let waiting = try sim.observe()
        sim.run(20)
        #expect(sim.mac.outstanding == 2)
        sim.writable = false
        _ = try sim.phone.setSharing([], id: UUID(), at: sim.now)
        sim.run(20)
        _ = try sim.phone.setSharing([.observations, .questions], id: UUID(), at: sim.now)
        sim.writable = true
        sim.run(20)
        let fresh = try sim.observe()
        sim.run(1000)
        #expect(!sim.ranIDs.contains(waiting))
        #expect(sim.ranIDs == [storing, fresh])
        #expect(sim.phone.status.lastRecorded == fresh)
    }

    /// The same for questions. Running them would also hold up the next one until its deadline.
    @Test(arguments: [300, 2500, 3500]) func `questions waiting on the Mac do not survive off and on again`(delay: Int) throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = delay
        let running = try sim.ask()
        let waiting = try (0..<3).map { _ in try sim.ask() }
        sim.run(20)
        #expect(sim.mac.outstanding == 4)
        sim.writable = false
        _ = try sim.phone.setSharing([.observations], id: UUID(), at: sim.now)
        sim.run(20)
        _ = try sim.phone.setSharing([.observations, .questions], id: UUID(), at: sim.now)
        sim.writable = true
        sim.run(20)
        let fresh = try sim.ask("Where is the book?")
        sim.run(12_000)
        #expect(sim.ranIDs == [running, fresh])
        #expect(try sim.results[fresh] == [.success(.answer(answer("Where is the book?")))])
        for id in [running] + waiting { #expect(sim.results[id] == [.failure(.notShared(.questions))]) }
    }

    /// The Mac cannot tell these from withdrawn ones, so it asks the phone to send them again.
    @Test(arguments: [0.0, 0.3]) func `questions still wanted survive another choice and run once`(loss: Double) throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        let questions = try (0..<4).map { try sim.ask("Question \($0)") }
        sim.run(20)
        #expect(sim.mac.outstanding == 4)
        sim.loss = loss
        _ = try sim.phone.setSharing([.questions], id: UUID(), at: sim.now)
        sim.run(12_000)
        #expect(sim.ranIDs.count == 4 && Set(sim.ranIDs) == Set(questions))
        for (index, id) in questions.enumerated() {
            #expect(try sim.results[id] == [.success(.answer(answer("Question \(index)")))])
        }
    }

    @Test(arguments: [(300, 0.0), (2500, 0.0), (3500, 0.0), (300, 0.3)])
    func `cancelled questions do not hold up the next one`(delay: Int, loss: Double) throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = delay
        let running = try sim.ask()
        let wanted = try sim.ask("Where is the bottle?")
        let cancelled = try (0..<2).map { _ in try sim.ask() }
        sim.run(20)
        #expect(sim.mac.outstanding == 4)
        sim.loss = loss
        for id in [running] + cancelled { sim.phone.cancel(id) }
        sim.run(5)
        let fresh = try sim.ask("Where is the book?")
        sim.run(11_000)
        if loss == 0 { #expect(sim.ranIDs.first == running && Set(sim.ranIDs.dropFirst()) == [wanted, fresh]) }
        #expect(sim.ranIDs.count == Set(sim.ranIDs).count)
        #expect(try sim.results[wanted] == [.success(.answer(answer("Where is the bottle?")))])
        #expect(try sim.results[fresh] == [.success(.answer(answer("Where is the book?")))])
        #expect(sim.phone.status.active == [.observations, .questions])
        #expect(sim.phone.outstanding == 0 && sim.mac.outstanding == 0)
    }

    /// Four requests are out and a frame waits for a free slot when a question is cancelled. Found by the lead.
    @Test(arguments: [false, true]) func `a cancelled question does not run when the window is full`(forgetting: Bool) throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        let questions = try (0..<4).map { _ in try sim.ask() }
        sim.run(20)
        let frame = try sim.observe()
        sim.run(20)
        #expect(sim.mac.outstanding == 4 && sim.phone.outstanding == 5)
        sim.phone.cancel(questions[1])
        sim.run(5)
        #expect(sim.sent("consent") == 2)  // At once, not when a slot is free.
        if forgetting {
            let forget = try sim.forget()
            sim.run(1800)
            #expect(sim.ranIDs == [questions[0], forget])
            #expect(sim.results[forget] == [.success(.forgotten(1))])
            return
        }
        sim.run(1800)
        #expect(sim.ranIDs.count == 4 && Set(sim.ranIDs) == [questions[0], questions[2], questions[3], frame])
        #expect(sim.phone.status.lastRecorded == frame && sim.phone.status.dropped == 0)
        for id in [questions[0], questions[2], questions[3]] {
            #expect(try sim.results[id] == [.success(.answer(answer("Where is the cup?")))])
        }
        #expect(sim.phone.outstanding == 0 && sim.mac.outstanding == 0)
    }

    /// The channel delivers the cancelled question again after the Mac dropped it. Reported by the lead.
    @Test(arguments: [false, true]) func `a late copy of a cancelled question does not run`(reconnecting: Bool) throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 300
        let running = try sim.ask(), cancelled = try sim.ask(), wanted = try sim.ask()
        sim.run(20)
        let copies = sim.sent.filter { String(decoding: $0, as: UTF8.self).contains(cancelled.uuidString) }
        #expect(copies.count == 1 && sim.mac.outstanding == 3)
        sim.phone.cancel(cancelled)
        sim.run(20)
        #expect(sim.mac.outstanding == 1)
        sim.mac.receive(copies[0], at: sim.macNow)
        sim.run(5)
        #expect(sim.mac.outstanding == 1)
        if reconnecting { sim.drop(); sim.connect(); sim.run(30) }
        // The wanted question was dropped with it, comes back by itself and runs once. Then every packet comes again.
        for _ in 0..<2 {
            sim.run(2000)
            #expect(sim.ranIDs == [running, wanted])
            for data in sim.sent { sim.mac.receive(data, at: sim.macNow) }
        }
        let forget = try sim.forget()
        sim.run(500)
        for data in sim.sent { sim.mac.receive(data, at: sim.macNow) }
        sim.run(500)
        #expect(sim.ranIDs == [running, wanted, forget])
        #expect(try sim.results[wanted] == [.success(.answer(answer("Where is the cup?")))])
        #expect(sim.results[cancelled] == [.failure(.cancelled)] && sim.results[forget] == [.success(.forgotten(1))])
    }

    /// Four slow questions must not delay the owner's "off", or the Mac would show sharing as on.
    @Test func `turning sharing off does not wait for questions`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 3000
        let questions = try (0..<4).map { _ in try sim.ask() }
        sim.run(20)
        let choice = UUID()
        _ = try sim.phone.setSharing([.questions], id: choice, at: sim.now)
        sim.run(20)
        #expect(sim.mac.status.active == [.questions])
        #expect(sim.results[choice] == [.success(.sharing([.questions]))])
        // A forget right after a cancel already makes the Mac drop the question.
        let consents = sim.sent("consent")
        sim.phone.cancel(questions[1])
        let forget = try sim.forget()
        sim.run(8000)
        #expect(sim.sent("consent") == consents)
        #expect(sim.ranIDs == [questions[0], forget])
    }

    /// The phone gives up a frame after 4 seconds and sends a newer one. The old one must not stay in front of
    /// the owner's question.
    @Test(arguments: [1500, 3000, 4500]) func `live sharing over a slow store does not starve questions`(delay: Int) throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = delay
        var questions: [UUID] = []
        for second in 0..<60 {
            try sim.observe()
            if second % 15 == 7 { questions.append(try sim.ask()) }
            for _ in 0..<10 {
                sim.run(100)
                #expect(sim.mac.outstanding <= 4)
            }
        }
        sim.run(15_000)
        for id in questions { #expect(try sim.results[id] == [.success(.answer(answer("Where is the cup?")))]) }
        #expect(sim.phone.outstanding == 0 && sim.mac.outstanding == 0)
    }

    @Test func `questions that timed out do not hold up the next one`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 4500
        let old = try (0..<4).map { _ in try sim.ask() }
        sim.run(12_050)
        #expect(sim.results[old[2]] == [.failure(.timedOut)] && sim.results[old[3]] == [.failure(.timedOut)])
        let fresh = try sim.ask("Where is the book?")
        sim.run(8000)
        #expect(sim.ranIDs == [old[0], old[1], old[2], fresh])  // The third was already running.
        #expect(try sim.results[fresh] == [.success(.answer(answer("Where is the book?")))])
    }

    /// The phone has at most two unfinished frames on the Mac, so a third means it gave up the oldest.
    @Test(arguments: [[2, 3, 4], [3, 4, 2], [3, 2, 4]]) func `only the newest two frames wait on the Mac`(order: [Int]) throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        let (now, session) = (Moment.now, UUID())
        func send(_ message: Message) throws {
            mac.receive(try Frame(session: session, message: message).encoded(), at: now)
        }
        mac.setAccepting([.observations, .questions])
        mac.attach(at: now)
        try send(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations, .questions]))
        try send(.request(Request(id: UUID(), sequence: 1, sentAt: now.wall, body: .ask(Question("Where is the cup?")))))
        var job = try #require(mac.poll(at: now).start)
        var ids: [Int: UUID] = [:], packets: [Int: Request] = [:]
        for sequence in order {
            let frame = try observation(at: now.wall)
            ids[sequence] = frame.id
            packets[sequence] = Request(id: frame.id, sequence: sequence, sentAt: now.wall, body: .observe(frame))
            try send(.request(try #require(packets[sequence])))
        }
        let replies = try mac.poll(at: now).frames.map { try Frame.decoded($0).message }
        #expect(replies.filter { if case .fault = $0 { true } else { false } } == [.fault(try #require(ids[2]), .stale)])
        mac.finish(job, .success(.answer(try answer("Where is the cup?"))), at: now)
        var ran: [Int] = []
        while let next = mac.poll(at: now).start {
            // The one the phone was told is stale comes again, now that there is room for it.
            try send(.request(try #require(packets[2])))
            #expect(try mac.poll(at: now).frames.map { try Frame.decoded($0).message } == [.fault(try #require(ids[2]), .stale)])
            job = next
            ran.append(job.request.sequence)
            mac.finish(job, .success(.recorded), at: now)
        }
        #expect(ran == order.filter { $0 != 2 })

        // A new phone session counts from 1 again, so the old numbers must not refuse its frames.
        mac.attach(at: now)
        let next = UUID(), frame = try observation(at: now.wall)
        mac.receive(try Frame(session: next, message: .hello(pair: PairIdentity(pairA).proof, scopes: [.observations])).encoded(), at: now)
        let first = Request(id: frame.id, sequence: 1, sentAt: now.wall, body: .observe(frame))
        mac.receive(try Frame(session: next, message: .request(first)).encoded(), at: now)
        #expect(mac.poll(at: now).start?.request.id == frame.id)
    }

    /// The first cancel makes the phone send the wanted question again, with its old sequence number.
    @Test func `a question repeated after one cancel can be cancelled too`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeDelay = 2500
        let running = try sim.ask()
        let (repeated, first) = (try sim.ask(), try sim.ask())
        sim.run(20)
        sim.phone.cancel(first)
        sim.run(1500)
        #expect(sim.mac.outstanding == 2)  // One runs and the repeated one waits.
        sim.phone.cancel(repeated)
        sim.run(5)
        let fresh = try sim.ask("Where is the book?")
        sim.run(8000)
        #expect(sim.ranIDs == [running, fresh])
    }

    @Test func `repeating the choice leaves the owner's own changes alone`() throws {
        var sim = Simulation()
        try sim.share()
        // The owner is still waiting for this choice when a question is cancelled.
        sim.loss = 1
        let choice = UUID()
        _ = try sim.phone.setSharing([.questions], id: choice, at: sim.now)
        let questions = try (0..<3).map { _ in try sim.ask() }
        sim.run(20)
        for id in questions {
            sim.phone.cancel(id)
            sim.run(5)
        }
        #expect(sim.phone.outstanding == 2)  // That choice and one repeat.
        sim.loss = 0
        sim.run(3000)
        #expect(sim.results[choice] == [.success(.sharing([.questions]))])
        #expect(Set(sim.results.keys).subtracting(questions + [choice]).count == 1)  // The choice from `share`.

        // A change made right after the cancel already does the job.
        var before = sim.sent("consent")
        let question = try sim.ask()
        sim.storeDelay = 500
        sim.run(20)
        sim.phone.cancel(question)
        _ = try sim.phone.setSharing([.observations, .questions], id: UUID(), at: sim.now)
        sim.run(100)
        #expect(sim.sent("consent") == before + 1)

        // A lost connection clears the Mac's queue, and the greeting carries the choice.
        sim.run(1000)
        before = sim.sent("consent")
        let last = try sim.ask()
        sim.run(20)
        sim.drop()
        sim.phone.cancel(last)
        sim.run(100)
        sim.connect()
        sim.run(1000)
        #expect(sim.phone.status.active == [.observations, .questions])
        #expect(sim.sent("consent") == before)
    }

    /// Cancelling often must not fill the channel or the window with repeated choices.
    @Test func `cancelling repeats the choice only when the Mac has the question`() throws {
        var sim = Simulation()
        try sim.share()
        let before = sim.sent("consent")
        sim.phone.cancel(try sim.ask())  // Never sent.
        sim.run(20)
        #expect(sim.sent("consent") == before)
        sim.storeDelay = 3000
        for _ in 0..<20 {
            let id = try sim.ask()
            sim.run(5)
            sim.phone.cancel(id)
            sim.run(5)
            #expect(sim.phone.outstanding <= 1)
        }
        #expect(sim.sent("consent") - before <= 20)
        #expect(sim.mac.outstanding <= 2)
        sim.run(5000)
        #expect(sim.phone.outstanding == 0 && sim.mac.outstanding == 0)
    }

    /// The phone has its result and has moved on. A copy of the forget is still on its way.
    @Test(arguments: [true, false]) func `a late copy of a finished forget erases nothing newer`(swapped: Bool) throws {
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        var (now, session) = (Moment.now, UUID())
        func send(_ message: Message) throws {
            mac.receive(try Frame(session: session, message: message).encoded(), at: now)
        }
        mac.setAccepting([.observations])
        mac.attach(at: now)
        try send(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations]))
        let forget = Request(id: UUID(), sequence: 1, sentAt: now.wall - 1, body: .forget)
        try send(.request(forget))
        mac.finish(try #require(mac.poll(at: now).start), .success(.forgotten(1)), at: now)
        // Either way the Mac no longer remembers the result.
        if swapped { mac.replaceStore() } else { now.instant += .seconds(31) }
        _ = mac.poll(at: now)

        // Until a newer frame arrives, the phone may still be waiting, so asking again must work.
        var waiting = mac
        waiting.receive(try Frame(session: session, message: .request(forget)).encoded(), at: now)
        #expect(waiting.poll(at: now).start?.request.id == forget.id)

        let frame = try observation(at: now.wall)
        try send(.request(Request(id: frame.id, sequence: 2, sentAt: now.wall, body: .observe(frame))))
        mac.finish(try #require(mac.poll(at: now).start), .success(.recorded), at: now)
        try send(.request(forget))
        #expect(mac.poll(at: now).start == nil)
    }

    /// The channel should never do this. If one did, a whole earlier session could pass for a new one.
    @Test(arguments: [true, false]) func `a finished session cannot be played back into a new channel`(phoneEnds: Bool) throws {
        var sim = Simulation()
        try sim.share()
        let old = try sim.observe()
        sim.run(100)
        let earlier = sim.sent
        _ = try sim.phone.setSharing([], id: UUID(), at: sim.now)
        sim.run(100)
        if phoneEnds { sim.phone.end(); sim.run(20) }
        sim.drop()
        sim.run(40_000)  // Neither side remembers the frame's ID any more.
        #expect(sim.mac.remembered == 0)
        sim.jobs = []

        sim.mac.setAccepting([.observations, .questions])
        sim.connect()
        for data in earlier { sim.mac.receive(data, at: sim.macNow) }
        sim.run(1000)
        #expect(!sim.ranIDs.contains(old))
        #expect(sim.mac.status.offered.isEmpty)
        #expect(sim.phone.status.phase == .ready)
    }

    @Test func `a question asked after forget waits for it`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeFails = true
        let forget = try sim.forget()
        let question = try sim.ask()
        sim.run(100)
        sim.storeFails = false
        sim.run(3000)
        #expect(sim.ranIDs == [forget, forget, question])
        #expect(sim.results[question]?.count == 1)
    }

    @Test func `an unanswered forget releases what waited for it`() throws {
        var sim = Simulation()
        try sim.share()
        sim.storeFails = true
        let forget = try sim.forget()
        sim.run(7000)
        let question = try sim.ask()
        let frame = try sim.observe()
        sim.run(900)
        sim.storeFails = false
        sim.run(3000)
        #expect(sim.results[forget] == [.failure(.rejected(.unavailable))])
        #expect(sim.results[question]?.count == 1)
        #expect(sim.phone.status.lastRecorded == frame)
    }

    /// The answer left the Mac before the erasure and arrives after it.
    @Test func `an answer from before a forget never arrives after it`() throws {
        var phone = PhoneSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels), seed: 1)
        let now = Moment.now
        phone.attach(at: now)
        let session = try Frame.decoded(#require(phone.poll(at: now, writable: true).frames.first)).session
        func deliver(_ message: Message) throws {
            phone.receive(try Frame(session: session, message: message).encoded(), at: now)
        }
        try deliver(.welcome(scopes: [], window: 4))
        let choice = UUID()
        _ = try phone.setSharing([.questions], id: choice, at: now)
        try deliver(.result(choice, .sharing([.questions])))
        let (question, forget) = (UUID(), UUID())
        try phone.ask(Question("Where is the cup?"), id: question, at: now)
        _ = phone.poll(at: now, writable: true)
        try phone.forget(id: forget, at: now)
        try deliver(.result(forget, .forgotten(1)))
        try deliver(.result(question, .answer(Answer(text: "The cup was on the left.", finding: .unknown))))
        let results = phone.poll(at: now, writable: true).finished.filter { $0.id == question }.map(\.result)
        #expect(results == [.failure(.superseded)])
    }

    @Test func `the phone does not name an erased frame as recorded`() throws {
        var sim = Simulation()
        try sim.share()
        let frame = try sim.observe()
        sim.run(50)
        #expect(sim.phone.status.lastRecorded == frame)
        try sim.forget()
        sim.run(50)
        #expect(sim.phone.status.lastRecorded == nil)
        #expect(sim.phone.status.recorded == 1)
    }

    /// A screen that closes cancels its tasks. The owner still asked for the erasure.
    @Test func `cancelling the wait for a forget still erases`() throws {
        var sim = Simulation()
        try sim.share()
        sim.writable = false
        let first = try sim.forget()
        sim.phone.cancel(first)
        sim.run(100)
        #expect(sim.results[first] == [.failure(.cancelled)])
        // Asking again replaces the unattended one instead of failing.
        let second = try sim.forget()
        sim.writable = true
        sim.run(1000)
        #expect(sim.ranIDs == [second])
        #expect(try sim.results[second]?.map { try $0.get() } == [.forgotten(1)])

        sim.writable = false
        let last = try sim.forget()
        sim.phone.cancel(last)
        sim.writable = true
        sim.run(1000)
        #expect(sim.ranIDs == [second, last])
        #expect(sim.results[last]?.count == 1)
    }
}

/// How an app's tasks meet the two actors.
struct ObserverTests {
    private func connected() async throws -> (PhoneBridge, MacBridge, FakeStore) {
        let store = FakeStore()
        let phone = PhoneBridge(pairID: pairA, labels: labels)
        let mac = MacBridge(pairID: pairA, labels: labels, store: store)
        let (a, b, _) = Pipe.pair()
        Task { await phone.run(on: a) }
        Task { await mac.run(on: b) }
        await mac.setAccepting([.observations, .questions])
        try await until { await phone.status.phase == .ready }
        return (phone, mac, store)
    }

    /// SwiftUI cancels a view's task when the view goes away and starts a new one when it returns.
    @Test(.timeLimit(.minutes(1))) func `a returning screen still sees status`() async throws {
        let (phone, mac, _) = try await connected()
        let gone = Task { for await status in phone.statusUpdates where status.active.count == 2 { return } }
        let goneMac = Task { for await status in mac.statusUpdates where status.offered.count == 2 { return } }
        try await Task.sleep(for: .milliseconds(20))
        gone.cancel()
        goneMac.cancel()
        await gone.value
        await goneMac.value

        let back = Task { () -> Bool in
            for await status in phone.statusUpdates where status.active.count == 2 { return true }
            return false
        }
        let backMac = Task { () -> Bool in
            for await status in mac.statusUpdates where status.offered.count == 2 { return true }
            return false
        }
        try await phone.setSharing([.observations, .questions])
        #expect(await back.value)
        #expect(await backMac.value)
    }

    @Test func `a cancelled task can stop sharing but not start anything`() async throws {
        let (phone, _, store) = try await connected()
        func cancelled(_ work: @escaping @Sendable () async throws -> Void) async -> (any Error)? {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await work()
            }
            if case .failure(let error) = await task.result { return error }
            return nil
        }
        #expect(await cancelled { try await phone.setSharing([.observations]) } as? BridgeError == .cancelled)
        #expect(await phone.status.requested.isEmpty)
        try await phone.setSharing([.observations, .questions])
        #expect(await cancelled { _ = try await phone.ask(Question("Where is the cup?")) } as? BridgeError == .cancelled)
        let frame = try observation(at: Date.now.timeIntervalSince1970)
        #expect(await cancelled { try await phone.share(frame) } as? BridgeError == .cancelled)
        _ = await cancelled { try await phone.setSharing([]) }
        #expect(await phone.status.requested.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await store.histories.isEmpty)
        #expect(await store.frames.isEmpty)
    }
}
