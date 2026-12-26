import Foundation
import Testing
@testable import OrionBridge

/// One line of the decision table. `check` states what should be true. The two flags pin what is true now,
/// so a fix or a regression both fail this test until someone updates the row.
struct ReplayCase: Sendable, CustomTestStringConvertible {
    typealias World = ConsentReplay
    let name: String
    /// What it takes to reach this state.
    let needs: String
    let expected: String
    let today: Bool
    let contract: Bool
    /// Runs the script and returns what was seen and whether it meets the expectation.
    let play: @Sendable (inout World) throws -> (seen: String, holds: Bool)
    var testDescription: String { name }

    func run(_ rules: ConsentReplay.StoreRules) throws -> (seen: String, holds: Bool) {
        var world = try World(rules, accepting: name.hasPrefix("Mac turns on") ? [] : [.observations, .questions])
        return try play(&world)
    }
}

private func outcome(_ result: Result<Reply, BridgeError>?) -> String {
    switch result {
    case .success(.forgotten(let count)): "told \(count) erased"
    case .success: "answered"
    case .failure(let error): "told it failed (\(error))"
    case nil: "told nothing"
    }
}

private let ordered = "Ordered channel"
private let refusedSend = "Reply not sent because the buffer was full, or a lossy channel"
private let unordered = "Unordered or lossy channel"

let replayCases: [ReplayCase] = [
    // Consent
    .init(name: "Revoke after a frame is stored", needs: ordered,
          expected: "Frame stays until Forget. Revoking stops sharing and erases nothing.", today: true, contract: true) { w in
        _ = try w.observe(); w.run(100); try w.revoke(); w.run(40_000)
        return ("\(w.rows.count) stored 40 s later, \(w.lateCommits) stored after revoke", w.rows.count == 1 && w.lateCommits == 0)
    },
    .init(name: "Revoke while one frame is storing and one waits", needs: ordered,
          expected: "Only the frame already storing may finish.", today: true, contract: true) { w in
        w.commitDelay = 300
        _ = try w.observe(); w.run(20); _ = try w.observe(); w.run(20); try w.revoke(); w.run(3000)
        return ("\(w.lateCommits) stored \(w.lateBy) ms after revoke", w.lateCommits <= 1)
    },
    .init(name: "Revoke while the store is stuck for 9 s", needs: ordered,
          expected: "Nothing is stored after the Mac's 5 s limit cancels the call.", today: false, contract: true) { w in
        w.commitDelay = 9000
        _ = try w.observe(); w.run(20); try w.revoke(); w.run(12_000)
        return ("\(w.lateCommits) stored" + (w.lateCommits > 0 ? " \(w.lateBy) ms after revoke" : ""), w.lateCommits == 0)
    },
    .init(name: "Revoke lost for 1 s with two frames sent", needs: unordered,
          expected: "At most the two frames already sent.", today: true, contract: true) { w in
        w.commitDelay = 300
        _ = try w.observe(); _ = try w.observe(); w.run(10)
        w.route = { message, _ in message.isConsent ? [] : [5] }
        try w.revoke(); w.run(1000)
        w.route = { _, _ in [5] }
        w.run(3000)
        return ("\(w.lateCommits) stored, last \(w.lateBy) ms after revoke", w.lateCommits <= 2)
    },
    .init(name: "Repeat of a stored frame arrives during revoke", needs: unordered,
          expected: "Stored once. The repeat is refused.", today: true, contract: true) { w in
        w.route = { message, _ in message.isObserve ? [5, 60] : [5] }
        _ = try w.observe(); w.run(30); try w.revoke(); w.run(1000)
        return ("\(w.runs) store call, \(w.lateCommits) after revoke", w.runs == 1 && w.lateCommits == 0)
    },
    .init(name: "Delayed frame arrives after revoke and a new opt-in", needs: unordered,
          expected: "Refused. Its own consent period ended.", today: true, contract: true) { w in
        w.route = { message, _ in message.isObserve ? [700] : [5] }
        _ = try w.observe(); w.run(10); try w.revoke(); w.run(100)
        try w.share([.observations]); w.run(2000)
        return ("\(w.lateCommits) stored \(w.lateBy) ms after revoke, phone counts it dropped", w.lateCommits == 0)
    },
    .init(name: "Channel stalls for 10 s after two frames are sent, then revoke", needs: ordered,
          expected: "At most the two frames already sent.", today: true, contract: true) { w in
        w.route = { _, toMac in [toMac ? 10_000 : 5] }
        _ = try w.observe(); _ = try w.observe(); w.run(10); try w.revoke(); w.run(20_000)
        return ("\(w.lateCommits) stored, last \(w.lateBy) ms after revoke", w.lateCommits <= 2)
    },
    .init(name: "Phone cannot send for 10 s after revoke, then recovers", needs: "Phone send buffer full, or a lossy channel",
          expected: "The Mac learns that sharing is off.", today: true, contract: true) { w in
        w.writable = false
        try w.revoke(); w.run(10_000)
        w.writable = true
        w.run(10_000)
        return ("Mac still shows \(w.mac.status.offered.count) scopes offered 20 s after revoke", w.mac.status.offered.isEmpty)
    },
    // Replies
    .init(name: "First replies to a frame are lost", needs: refusedSend,
          expected: "Stored once, then confirmed.", today: true, contract: true) { w in
        w.route = { message, _ in message.isReceipt ? [] : [5] }
        let id = try w.observe(); w.run(400)
        w.route = { _, _ in [5] }
        w.run(3000)
        return ("\(w.runs) store call, phone \(w.confirmed.contains(id) ? "confirmed" : "never told")",
                w.runs == 1 && w.confirmed.contains(id))
    },
    .init(name: "Store commits, then replies 4.5 s later", needs: ordered,
          expected: "The phone does not count a stored frame as dropped.", today: false, contract: false) { w in
        w.replyDelay = 4500
        _ = try w.observe(); w.run(10_000)
        return ("\(w.unconfirmedRows) stored, phone counts \(w.phone.status.dropped) dropped", w.phone.status.dropped == 0)
    },
    // Mac restart
    .init(name: "Mac restarts while a frame is storing", needs: ordered,
          expected: "Nothing is stored after the Mac's consent is gone.", today: false, contract: false) { w in
        w.commitDelay = 300
        _ = try w.observe(); w.run(100); w.restartMac(accepting: []); w.connect(); w.run(3000)
        return ("\(w.lateCommits) stored \(w.lateBy) ms after restart, phone counts \(w.phone.status.dropped) dropped",
                w.lateCommits == 0)
    },
    .init(name: "Phone shares after a Mac restart with no new acceptance", needs: ordered,
          expected: "Nothing leaves the phone.", today: true, contract: true) { w in
        w.run(50); w.restartMac(accepting: []); w.connect(); w.run(200)
        let refused = (try? w.observe()) == nil
        w.run(1000)
        return (refused ? "Phone refused, \(w.rows.count) stored" : "Phone sent it", refused && w.rows.isEmpty)
    },
    .init(name: "Mac restarts while a forget is running", needs: ordered,
          expected: "Erased, and the phone is told 1.", today: false, contract: true) { w in
        _ = try w.observe(); w.run(100)
        w.commitDelay = 300
        let id = try w.forget(); w.run(100); w.restartMac(accepting: []); w.connect(); w.run(3000)
        let told = outcome(w.results[id])
        return ("\(w.rows.count) left, phone \(told)", w.rows.isEmpty && told == "told 1 erased")
    },
    .init(name: "Forget never arrives and the phone stays away 20 s", needs: ordered,
          expected: "The phone reports failure. The frame is still stored.", today: true, contract: true) { w in
        _ = try w.observe(); w.run(100)
        w.route = { _, toMac in toMac ? [] : [5] }
        let id = try w.forget(); w.run(100); w.restartMac(accepting: []); w.run(21_000)
        return ("\(w.rows.count) left, phone \(outcome(w.results[id]))",
                w.rows.count == 1 && outcome(w.results[id]).hasPrefix("told it failed"))
    },
    .init(name: "Forget reply lost, a new frame shared, Mac restarts", needs: refusedSend,
          expected: "The retried forget erases no confirmed newer frame.", today: true, contract: true) { w in
        _ = try w.observe(); w.run(100)
        w.route = { message, _ in message.isForgotten ? [] : [5] }
        _ = try w.forget(); w.run(200)
        let newer = try w.observe(); w.run(200)
        w.restartMac(accepting: [.observations]); w.connect()
        w.route = { _, _ in [5] }
        w.run(3000)
        let lost = w.confirmed.contains(newer) && w.rows[newer] == nil
        return (lost ? "Confirmed newer frame erased" : "Newer frame waited on the phone and was dropped unsent", !lost)
    },
    .init(name: "Faulty phone resends an erased frame after a Mac restart", needs: "Faulty phone",
          expected: "Refused.", today: false, contract: true) { w in
        let captured = w.now.wall
        w.run(5); _ = try w.observe(); w.run(100)
        _ = try w.forget(); w.run(100)
        w.restartMac(accepting: [.observations]); w.connect(); w.run(100)
        try w.inject(capturedAt: captured, sequence: 99); w.run(1000)
        return ("\(w.rows.count) erased-period frame stored", w.rows.isEmpty)
    },
    // Order and queues
    .init(name: "Newer frame overtakes a forget", needs: unordered,
          expected: "The newer frame stays.", today: true, contract: true) { w in
        _ = try w.observe(); w.run(100)
        w.route = { message, _ in message.isForget ? [300] : [5] }
        _ = try w.forget(); w.run(10)
        let newer = try w.observe(); w.run(2000)
        return ("Confirmed newer frame \(w.rows[newer] == nil ? "erased" : "kept")", w.confirmed.contains(newer) && w.rows[newer] != nil)
    },
    .init(name: "Forget behind a store stuck for 9 s", needs: ordered,
          expected: "Erased, and the phone is told so.", today: false, contract: true) { w in
        w.commitDelay = 9000
        _ = try w.observe(); w.run(20)
        w.commitDelay = 5
        let id = try w.forget(); w.run(15_000)
        return ("\(w.rows.count) left, phone \(outcome(w.results[id]))",
                w.rows.isEmpty && outcome(w.results[id]).hasSuffix("erased"))
    },
    .init(name: "Question behind a store stuck for 9 s", needs: ordered,
          expected: "Answered once within its 12 s limit.", today: true, contract: true) { w in
        w.commitDelay = 9000
        _ = try w.observe(); w.run(20)
        w.commitDelay = 5
        let id = try w.ask(); w.run(13_000)
        return ("\(outcome(w.results[id])), \(w.runs) store calls", outcome(w.results[id]) == "answered" && w.runs == 2)
    },
    .init(name: "Forget meets a full Mac queue", needs: "Faulty phone",
          expected: "Retried after the queue drains. Nothing older survives.", today: true, contract: true) { w in
        w.commitDelay = 300
        let captured = w.now.wall
        w.run(5)
        for index in 0..<10 { try w.inject(capturedAt: captured, sequence: 100 + index); if index == 0 { w.run(5) } }
        let id = try w.forget(); w.run(7000)
        return ("\(w.rows.count) left, phone \(outcome(w.results[id]))",
                w.rows.isEmpty && outcome(w.results[id]).hasSuffix("erased"))
    },
    .init(name: "Mac turns on and its notice is lost", needs: refusedSend,
          expected: "The phone learns that sharing can start.", today: true, contract: true) { w in
        w.route = { message, _ in message.isScopes ? [] : [5] }
        w.mac.setAccepting([.observations, .questions]); w.run(200)
        w.route = { _, _ in [5] }
        w.run(30_000)
        return ("Phone sees \(w.phone.status.active.count) of 2 scopes 30 s later", w.phone.status.active.count == 2)
    },
    .init(name: "Mac switches off then on and the notices swap", needs: unordered,
          expected: "The phone ends with the Mac's last choice.", today: true, contract: true) { w in
        w.route = { message, _ in message.isScopes ? [300] : [5] }
        w.mac.setAccepting([]); w.run(10)
        w.route = { _, _ in [5] }
        w.mac.setAccepting([.observations, .questions]); w.run(30_000)
        return ("Phone sees \(w.phone.status.active.count) of 2 scopes 30 s later", w.phone.status.active.count == 2)
    },
    .init(name: "Phone clock moves back a minute, then Forget", needs: ordered,
          expected: "Every stored frame is erased.", today: true, contract: true) { w in
        _ = try w.observe(); w.run(100)
        w.clockShift = -60
        let id = try w.forget(); w.run(200)
        return ("\(w.rows.count) left, phone \(outcome(w.results[id]))", w.rows.isEmpty)
    }
]

/// The longest and largest tail over every combination of revoke time, link delay and store time.
struct RevokeSweep: Equatable {
    var runs = 0
    var mostCommits = 0
    var mostStartedAfterArrival = 0
    var longest = 0
    var withLateCommit = 0

    static func measure(link: Int, store: Int, ordered: Bool = true) throws -> RevokeSweep {
        var sweep = RevokeSweep()
        for gap in stride(from: 0, through: 2 * (link + store) + 50, by: 5) {
            var world = try ConsentReplay(.today)
            world.route = { _, _ in [link] }
            world.commitDelay = store
            for _ in 0..<3 { _ = try world.observe() }  // Two leave at once. The third waits on the phone.
            world.run(gap)
            try world.revoke()
            world.run(link)
            let startedByArrival = world.runs
            world.run(2 * (link + store) + 100)  // Nothing new starts, so this covers both frames.
            sweep.runs += 1
            sweep.mostCommits = max(sweep.mostCommits, world.lateCommits)
            sweep.mostStartedAfterArrival = max(sweep.mostStartedAfterArrival, world.runs - startedByArrival)
            sweep.longest = max(sweep.longest, world.lateBy)
            if world.lateCommits > 0 { sweep.withLateCommit += 1 }
        }
        return sweep
    }
}

/// Delivers six messages to the Mac in every possible order. The store finishes each job at once.
struct ArrivalOrders {
    private(set) var orders = 0
    private(set) var wrongConsent = 0
    private(set) var earlierPeriod = 0
    private(set) var revived = 0
    private(set) var newerLost = 0
    /// The same four counts when the messages arrive as sent.
    private(set) var inSentOrder = 0

    init(_ rules: ConsentReplay.StoreRules) throws {
        let session = UUID()
        let frames = try [1, 4, 6].map { try observation(at: 100 + Double($0) / 10) }
        let bodies: [Request.Body] = [.observe(frames[0]), .consent([]), .consent([.observations]), .observe(frames[1]),
                                      .forget, .observe(frames[2])]
        let sent = try bodies.enumerated().map { index, body in
            let id = if case .observe(let frame) = body { frame.id } else { UUID() }
            let request = Request(id: id, sequence: index + 2, sentAt: 100 + Double(index + 1) / 10, body: body)
            return try Frame(session: session, message: .request(request)).encoded()
        }
        let hello = try Frame(session: session, message: .hello(pair: PairIdentity(pairA).proof, scopes: [.observations])).encoded()
        let now = Moment.now

        func play(_ order: [Int]) -> [Bool] {
            var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
            mac.setAccepting([.observations])
            mac.attach(at: now)
            mac.receive(hello, at: now)
            var rows: [UUID: TimeInterval] = [:]
            var recorded: Set<UUID> = []
            var cutoff = -TimeInterval.infinity
            var revoked = false
            var earlier = false
            for index in order {
                if index == 1 { revoked = true }
                mac.receive(sent[index], at: now)
                while let job = mac.poll(at: now).start {
                    var result: Result<Reply, BridgeFault> = .success(.recorded)
                    if case .observe(let frame) = job.request.body {
                        if rules == .contract, frame.capturedAt <= cutoff {
                            result = .failure(.stale)
                        } else {
                            rows[frame.id] = frame.capturedAt
                            recorded.insert(frame.id)
                            if frame.id == frames[0].id, revoked { earlier = true }
                        }
                    } else {
                        cutoff = job.request.sentAt
                        rows = [:]
                        result = .success(.forgotten(0))
                    }
                    mac.finish(job, result, at: now)
                }
            }
            return [mac.status.offered != [.observations], earlier,
                    rows[frames[0].id] != nil || rows[frames[1].id] != nil,
                    recorded.contains(frames[2].id) && rows[frames[2].id] == nil]
        }

        func visit(_ prefix: [Int], _ rest: [Int]) {
            guard !rest.isEmpty else {
                let bad = play(prefix)
                orders += 1
                if bad[0] { wrongConsent += 1 }
                if bad[1] { earlierPeriod += 1 }
                if bad[2] { revived += 1 }
                if bad[3] { newerLost += 1 }
                if prefix == Array(0..<6) { inSentOrder = bad.count { $0 } }
                return
            }
            for (position, next) in rest.enumerated() {
                var remaining = rest
                remaining.remove(at: position)
                visit(prefix + [next], remaining)
            }
        }
        visit([], Array(0..<6))
    }
}

struct ConsentReplayTests {
    @Test func `every arrival order keeps the last consent and never revives an erased frame`() async throws {
        for rules in [ConsentReplay.StoreRules.today, .contract] {
            let orders = try await offPool { try ArrivalOrders(rules) }
            #expect(orders.orders == 720)
            #expect(orders.inSentOrder == 0)
            #expect(orders.wrongConsent == 0)
            #expect(orders.revived == 0)
            #expect(orders.newerLost > 0)  // The phone holds newer frames until a forget ends, so only a faulty phone does this.
            #expect(orders.earlierPeriod == 0)
        }
    }

    @Test(arguments: replayCases) func `behavior matches the decision table`(row: ReplayCase) async throws {
        let (today, contract, again) = try await offPool { (try row.run(.today), try row.run(.contract), try row.run(.today)) }
        #expect(today.holds == row.today, "Today: \(today.seen)")
        #expect(contract.holds == row.contract, "With the contract: \(contract.seen)")
        // A second run gives the same text, so the table can be compared between commits.
        #expect(again.seen == today.seen)
    }

    static let grid = [5, 50, 200].flatMap { link in [5, 50, 300, 1000].map { (link, $0) } }

    @Test(arguments: grid) func `no store call starts after the Mac has the revoke`(link: Int, store: Int) async throws {
        let sweep = try await offPool { try RevokeSweep.measure(link: link, store: store) }
        #expect(sweep.mostStartedAfterArrival == 0)
        #expect(sweep.longest <= link + store)
    }

    /// Writes the table when ORION_BRIDGE_TABLE names a file.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ORION_BRIDGE_TABLE"] != nil))
    func `write the decision table`() throws {
        let path = try #require(ProcessInfo.processInfo.environment["ORION_BRIDGE_TABLE"])
        var text = "| # | Case | Needs | Expected | Observed today | Met | Observed with the contract | Met |\n"
        text += "| --- | --- | --- | --- | --- | --- | --- | --- |\n"
        for (index, row) in replayCases.enumerated() {
            let (today, contract) = (try row.run(.today), try row.run(.contract))
            text += "| \(index + 1) | \(row.name) | \(row.needs) | \(row.expected) | \(today.seen) | \(today.holds ? "yes" : "**no**")"
                + " | \(contract.seen) | \(contract.holds ? "yes" : "**no**") |\n"
        }
        text += "\n| Link delay ms | Store time ms | Revoke times tried | With a late commit | Most late commits | Longest ms after revoke |\n"
        text += "| --- | --- | --- | --- | --- | --- |\n"
        for (link, store) in Self.grid {
            let sweep = try RevokeSweep.measure(link: link, store: store)
            text += "| \(link) | \(store) | \(sweep.runs) | \(sweep.withLateCommit) | \(sweep.mostCommits) | \(sweep.longest) |\n"
        }
        text += "\n| Store | Arrival orders | Wrong final consent | Frame from an ended consent period stored | Erased frame revived | Confirmed newer frame lost |\n"
        text += "| --- | --- | --- | --- | --- | --- |\n"
        for (name, rules) in [("Today", ConsentReplay.StoreRules.today), ("Contract", .contract)] {
            let orders = try ArrivalOrders(rules)
            text += "| \(name) | \(orders.orders) | \(orders.wrongConsent) | \(orders.earlierPeriod) | \(orders.revived) | \(orders.newerLost) |\n"
        }
        try Data(text.utf8).write(to: URL(filePath: path))
    }
}
