import Foundation
import Testing
@testable import OrionBridge

/// Both real sessions, a store that fails in every way a store can, and a scripted clock. One seed picks every
/// delay, loss, repeat, reorder, reconnect, failure, restart and owner action, so a failure repeats exactly.
/// Rules are checked with true order of creation, not with the phone's wall clock.
struct Interleaving {
    struct Broken: Error, CustomStringConvertible { let description: String }

    /// What the test knows about a request that the Mac cannot know.
    private struct Origin { let order: Int; let pair: UUID; var frame: Observation? }
    private struct Packet { let at: Int; let toMac: Bool; let data: Data; let link: Int }
    private struct Work {
        let job: MacSession.Job
        let pair: UUID
        let server: Int
        var commitAt: Int?
        let replyAt: Int
        let startedAt: Int
        let fails: Bool
        let obeysCancel: Bool
        var result: Result<Reply, BridgeFault>?
    }

    private let ordered: Bool
    /// Follows handoffs/store.md. Without it the store forgets nothing about a forget, as the older server does.
    private let paired: Bool
    private var random: SplitMix
    private var time = 0
    private var shift: TimeInterval = 0
    private let start = ContinuousClock.now

    private var pair = pairA
    private var phone: PhoneSession
    private var mac: MacSession
    private var link = 0
    private var connected = false
    private var calm = false
    private var packets: [Packet] = []
    private var old: [Packet] = []
    private var lastArrival = [0, 0]
    private var work: Work?
    private var orphans: [Work] = []

    private var rows: [UUID: [UUID: TimeInterval]] = [:]
    private var receipts: [UUID: Int] = [:]
    private var cutoffs: [UUID: TimeInterval] = [:]

    /// Counts replacements by an empty server. Late work for an earlier one changes nothing here.
    private var server = 0
    /// Whether something that can still refuse an erased frame remembers the forget.
    private var remembersForget = true
    private var phoneID: UUID?

    private var order = 0
    private var frames: [UUID: Origin] = [:]
    private var forgets: [UUID: Origin] = [:]
    private var open: Set<UUID> = []
    private var finished: [UUID: Result<Reply, BridgeError>] = [:]
    /// Forgets the phone stopped waiting for. They may still run.
    private var abandoned: Set<UUID> = []
    private var erasedBefore: [UUID: Int] = [:]
    /// Forgets the Mac acknowledged and still has to run, unless its store fails or it restarts.
    private var owed: Set<UUID> = []
    private var ran: Set<UUID> = []
    /// The newest forget the store finished. It covers every older one.
    private var covered = 0
    /// Forgets from a phone session that is gone. Nothing can send them again, so they must run before newer frames.
    private var left: Set<UUID> = []
    private var endedSequence = 0
    /// Sequence number of every forget the phone sent.
    private var forgetSequences: [UUID: Int] = [:]
    /// The newest forget this Mac acknowledged in each phone session.
    private var acceptedForget: [UUID: Int] = [:]
    /// The same for choices.
    private var consentSequences: [UUID: Int] = [:]
    private var acceptedConsent: [UUID: Int] = [:]
    /// Frames the Mac itself called stale, with the newest number they had. Copies must not reach the store.
    private var frameSequences: [UUID: Int] = [:]
    private var refusedFrames: [UUID: Int] = [:]
    private var refusedByStore: Set<UUID> = []
    /// The session that last delivered each question.
    private var askedIn: [UUID: UUID] = [:]
    private(set) var counts: [String: Int] = [:]

    init(seed: Int, ordered: Bool, paired: Bool) {
        self.ordered = ordered
        self.paired = paired
        random = SplitMix(state: UInt64(seed))
        let limits = BridgeLimits(labels: labels)
        phone = PhoneSession(pair: PairIdentity(pairA), limits: limits, seed: UInt64(seed))
        mac = MacSession(pair: PairIdentity(pairA), limits: limits)
    }

    private var now: Moment {
        Moment(instant: start + .milliseconds(time), wall: 1_700_000_000 + Double(time) / 1000 + shift)
    }
    private mutating func chance(_ percent: Int) -> Bool { !calm && Int.random(in: 0..<100, using: &random) < percent }
    private mutating func pick(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &random) }
    private mutating func count(_ name: String) { counts[name, default: 0] += 1 }

    // MARK: Script

    mutating func play() throws {
        mac.setAccepting([.observations, .questions])
        connect()
        for _ in 0..<1500 {
            if chance(12) { try act() }
            try step()
            time += 10
        }
        // The channel, the store and both owners settle. Everything outstanding must end.
        calm = true
        mac.setAccepting([.observations, .questions])
        if !connected { connect() }
        for _ in 0..<1000 { try step(); time += 50 }
        if phone.status.phase != .ready {
            // A greeting replayed from an earlier channel can take this one. The app has to reconnect.
            count("needed another connection")
            disconnect()
            connect()
            mac.setAccepting([.observations, .questions])
            for _ in 0..<100 { try step(); time += 50 }
        }
        try require(phone.status.phase == .ready, "The phone did not recover: \(phone.status.phase), Mac \(mac.status.phase)")
        _ = try phone.setSharing([.observations, .questions], id: UUID(), at: now)
        for _ in 0..<800 { try step(); time += 50 }
        try require(owed.isEmpty, "The Mac acknowledged a forget and never ran it")
        try require(open.isEmpty, "\(open.count) requests never finished")
        try require(phone.status.active.count == 2 && mac.status.active.count == 2, "Consent did not settle")
        try require(phone.outstanding == 0 && mac.outstanding == 0 && mac.remembered == 0, "Work was left behind")
        try require(phone.poll(at: now, writable: true).wake == nil && mac.poll(at: now).wake == nil, "A timer was left behind")
    }

    private mutating func connect() {
        link += 1
        connected = true
        lastArrival = [time, time]
        phone.attach(at: now)
        mac.attach(at: now)
        // Packets from an earlier channel show up on this one.
        for packet in old where chance(30) {
            packets.append(Packet(at: time + pick(0...300), toMac: packet.toMac, data: packet.data, link: link))
            count("replayed packets")
        }
        old = []
    }

    private mutating func disconnect(tellMac: Bool = true) {
        connected = false
        old = Array(packets.suffix(12))
        packets = []
        phone.detach(at: now)
        if tellMac { mac.detach(at: now) }
    }

    private mutating func act() throws {
        order += 1
        switch pick(0...99) {
        case 0..<40:
            let frame = try observation(at: now.wall)
            guard (try? phone.share(frame, at: now)) != nil else { return }
            frames[frame.id] = Origin(order: order, pair: pair, frame: frame)
        case 40..<55:
            let id = UUID()
            guard (try? phone.ask(Question("Where is the cup?"), id: id, at: now)) != nil else { return }
            open.insert(id)
            if chance(15) { phone.cancel(id) }
        case 55..<65:
            let id = UUID()
            guard (try? phone.forget(id: id, at: now)) != nil else { return }
            forgets[id] = Origin(order: order, pair: pair)
            open.insert(id)
            if chance(25) { phone.cancel(id); abandoned.insert(id) }
            count("forgets")
        case 65..<77:
            // Sometimes off and on again before anything else can arrive.
            for scopes: Set<SharingScope> in chance(50) ? [[], [.observations, .questions]] : [pick(0...1) == 0 ? [] : [.questions]] {
                let id = UUID()
                guard (try? phone.setSharing(scopes, id: id, at: now)) == true else { return }
                open.insert(id)
                if chance(15) { phone.cancel(id) }
                if chance(70) { try step(); time += 10 }
            }
        case 77..<82: mac.setAccepting(chance(40) ? [] : [.observations, .questions])
        case 82..<86: if connected { disconnect() }
        case 86..<92:
            // A new link can arrive before either side notices that the old one died.
            if connected, chance(50) { old = Array(packets.suffix(12)); packets = [] }
            connect()
            if mac.status.accepting.isEmpty { mac.setAccepting([.observations, .questions]) }
        case 92..<95:
            mac.replaceStore()
            count("store swaps")
            guard chance(40) else { return }
            server += 1
            rows = [:]
            receipts = [:]
            cutoffs = [:]
            if paired { remembersForget = false }
        case 95..<97 where paired:
            disconnect(tellMac: false)
            restartMac()
            count("Mac restarts")
        case 95..<97: try resendOldFrame()
        case 97 where chance(50):
            replacePhone()
        case 97:
            phone.end()
            mac.end(at: now)
            try step()
            disconnect()
            pair = pair == pairA ? pairB : pairA
            let limits = BridgeLimits(labels: labels)
            phone = PhoneSession(pair: PairIdentity(pair), limits: limits, seed: random.next())
            phoneID = nil  // A replayed packet from the old phone says nothing about the new one's numbers.
            endedSequence = 0
            restartMac()
            if !paired { remembersForget = false }
            count("pair changes")
        case 98 where !ordered:
            shift -= Double(pick(1...4))
            if !paired { remembersForget = false }
        case 98, 99: try resendOldFrame()
        default: break
        }
    }

    /// The app closes its session and makes a new one for the same pair. The Mac keeps running.
    private mutating func replacePhone() {
        if chance(50) { phone.end() }
        let output = phone.poll(at: now, writable: connected)
        for data in output.frames { carry(data, toMac: true) }
        for item in output.finished { finished[item.id] = item.result }
        for id in open where forgets[id] != nil { abandoned.insert(id) }
        left.formUnion(abandoned)
        open = []
        // Frames already sent may still arrive before the old link closes.
        if connected, chance(50) {
            for packet in packets.filter({ $0.toMac && $0.link == link }).sorted(by: { $0.at < $1.at }) {
                mac.receive(packet.data, at: now)
            }
        }
        disconnect()
        phone = PhoneSession(pair: PairIdentity(pair), limits: BridgeLimits(labels: labels), seed: random.next())
        phoneID = nil
        endedSequence = 0
        count("phone replacements")
    }

    /// A faulty phone sends a frame it already dropped or erased, as if it were new. Frames made after a forget
    /// that is still open are left out, because the phone holds those and would count them as confirmed.
    private mutating func resendOldFrame() throws {
        let limit = forgets.filter { open.contains($0.key) }.map(\.value.order).min() ?? .max
        guard remembersForget, connected, let phoneID,
              let old = frames.values.filter({ $0.pair == pair && $0.order < limit }).sorted(by: { $0.order < $1.order }).suffix(12)
                .randomElement(using: &random), let frame = old.frame else { return }
        let request = Request(id: frame.id, sequence: 1_000_000 + order, sentAt: frame.capturedAt + 1, body: .observe(frame))
        packets.append(Packet(at: time, toMac: true, data: try Frame(session: phoneID, message: .request(request)).encoded(), link: link))
        count("resent old frames")
    }

    private mutating func restartMac() {
        if var work, work.result == nil {
            if work.commitAt == nil { work.commitAt = time + 50 }
            // The older store keeps no cutoff, so it cannot refuse a write that outlives its Mac. Only the paired one can.
            if !paired { work.commitAt = time }
            orphans.append(work)
        }
        work = nil
        owed = []
        left = []
        acceptedForget = [:]
        mac = MacSession(pair: PairIdentity(pair), limits: BridgeLimits(labels: labels))
        mac.setAccepting([.observations, .questions])
    }

    // MARK: Clock

    private func require(_ holds: Bool, _ message: String) throws {
        if !holds { throw Broken(description: "\(message) at \(time) ms") }
    }

    private mutating func step() throws {
        let due = packets.filter { $0.at <= time }.sorted { $0.at < $1.at }
        packets.removeAll { $0.at <= time }
        for packet in due where connected && packet.link == link {
            guard packet.toMac else { phone.receive(packet.data, at: now); continue }
            mac.receive(packet.data, at: now)
            let frame = try Frame.decoded(packet.data)
            if case .request(let request) = frame.message, case .ask = request.body { askedIn[request.id] = frame.session }
            if frame.session == phoneID, case .request(let request) = frame.message, case .consent(let scopes) = request.body,
               !scopes.contains(.observations) {
                endedSequence = max(endedSequence, request.sequence)
            }
        }
        try runStore()

        let writable = connected && !chance(5)
        let fromPhone = phone.poll(at: now, writable: writable)
        if let fault = WakeCheck.fault(in: phone, after: fromPhone, at: now, writable: writable) { try require(false, fault) }
        for item in fromPhone.finished { try finish(item.id, item.result) }
        if let id = phone.status.lastRecorded, finished[id] == nil {
            finished[id] = .success(.recorded)
            count("confirmed frames")
        }
        for data in fromPhone.frames {
            phoneID = try Frame.decoded(data).session
            if case .request(let request) = try Frame.decoded(data).message, request.body.scope == .observations {
                try require(phone.status.requested.contains(.observations), "A frame left the phone after a revoke")
            }
            if case .request(let request) = try Frame.decoded(data).message {
                if case .consent = request.body { consentSequences[request.id] = request.sequence }
                if case .observe = request.body { frameSequences[request.id] = request.sequence }
            }
            if case .request(let request) = try Frame.decoded(data).message, request.body == .forget {
                forgetSequences[request.id] = request.sequence
            }
            carry(data, toMac: true)
        }
        let fromMac = mac.poll(at: now)
        if let fault = WakeCheck.fault(in: mac, after: fromMac, at: now) { try require(false, fault) }
        if fromMac.cancelRunning, let current = work, current.result == nil, current.obeysCancel {
            work = nil
            if time - current.startedAt >= 5000 { owed.remove(current.job.request.id) }
            mac.finish(current.job, .failure(.unavailable), at: now)
        }
        for data in fromMac.frames {
            let sent = try Frame.decoded(data)
            if case .result(let id, .sharing) = sent.message, let sequence = consentSequences[id] {
                acceptedConsent[sent.session] = max(acceptedConsent[sent.session] ?? 0, sequence)
            }
            if case .fault(let id, .stale) = sent.message, !refusedByStore.contains(id), let sequence = frameSequences[id] {
                refusedFrames[id] = sequence
                count("refused frames")
            }
            if case .ack(let id) = sent.message, let sequence = forgetSequences[id] {
                acceptedForget[sent.session] = max(acceptedForget[sent.session] ?? 0, sequence)
            }
            if case .ack(let id) = try Frame.decoded(data).message, let forget = forgets[id], forget.order > covered, !ran.contains(id) {
                owed.insert(id)
                count("accepted forgets")
            }
            // The Mac took its word back, and the phone knows to ask again. This can follow an ack in one poll.
            if case .fault(let id, .unavailable) = sent.message { owed.remove(id) }
            if case .result(let id, .recorded) = try Frame.decoded(data).message, let origin = frames[id] {
                let erased = forgets.contains { $0.value.pair == pair && $0.value.order > origin.order }
                try require(rows[pair]?[id] != nil || erased, "The Mac confirmed a frame its store does not have")
            }
            if !chance(5) { carry(data, toMac: false) }
        }
        if let job = fromMac.start { try begin(job) }

        try require(phone.status.active.isSubset(of: phone.status.requested), "The Mac turned sharing on")
        try require(phone.outstanding <= 11, "The phone holds \(phone.outstanding) requests")
        try require(mac.outstanding <= 10 && mac.remembered <= 1024, "The Mac holds \(mac.outstanding) requests")
        counts["most on phone"] = max(counts["most on phone"] ?? 0, phone.outstanding)
        counts["most on Mac"] = max(counts["most on Mac"] ?? 0, mac.outstanding)
    }

    private mutating func carry(_ data: Data, toMac: Bool) {
        guard connected else { return }
        let side = toMac ? 1 : 0
        for _ in 0..<(!ordered && chance(25) ? 2 : 1) {
            if !ordered, chance(15) { continue }
            var at = time + (calm ? 10 : pick(5...(chance(ordered ? 5 : 30) ? 2000 : 80)))
            if ordered { at = max(at, lastArrival[side]); lastArrival[side] = at }
            packets.append(Packet(at: at, toMac: toMac, data: data, link: link))
        }
    }

    private mutating func finish(_ id: UUID, _ result: Result<Reply, BridgeError>) throws {
        try require(finished[id] == nil, "A request finished twice")
        finished[id] = result
        open.remove(id)
        switch result {
        case .success(.forgotten):
            let origin = forgets[id]!
            erasedBefore[origin.pair] = max(erasedBefore[origin.pair] ?? 0, origin.order)
            count("confirmed forgets")
            try checkErased()
        case .success(.answer(let answer)):
            count("answers")
            for quoted in answer.text.split(separator: " ").compactMap({ UUID(uuidString: String($0)) }) {
                let origin = frames[quoted]!
                try require(origin.pair == pair, "An answer quotes another pair")
                try require(origin.order > erasedBefore[pair] ?? 0, "An answer quotes erased evidence")
            }
        case .failure where forgets[id] != nil: abandoned.insert(id)
        default: break
        }
    }

    // MARK: Store

    private mutating func begin(_ job: MacSession.Job) throws {
        try require(work == nil, "Two store calls overlap")
        if case .observe = job.request.body {
            try require(job.request.sequence > endedSequence, "A frame from an ended sharing period was stored")
            try require(job.request.sequence > refusedFrames[job.request.id] ?? 0, "A frame the Mac called stale was stored")
        }
        if case .ask = job.request.body, let session = askedIn[job.request.id], let choice = acceptedConsent[session] {
            try require(job.request.sequence > choice, "A question from before the phone's latest choice ran")
            count("questions after a choice")
        }
        if case .ask = job.request.body, let session = askedIn[job.request.id], let forget = acceptedForget[session] {
            try require(job.request.sequence > forget, "A question the phone gave up ran after its forget was accepted")
            count("questions after a forget")
        }
        let stuck = chance(2)
        let delay = calm ? 5 : pick(5...(chance(10) ? 900 : 60))
        let fails = chance(8)
        // A failed call may have done its work first, and a cancelled call may still finish it.
        work = Work(job: job, pair: pair, server: server, commitAt: fails && chance(50) ? nil : time + (stuck ? pick(2000...7000) : delay),
                    replyAt: time + (stuck ? 7000 : delay) + pick(0...40), startedAt: time, fails: fails, obeysCancel: chance(50))
    }

    private mutating func runStore() throws {
        for orphan in orphans where orphan.commitAt! <= time { _ = try commit(orphan) }
        orphans.removeAll { $0.commitAt! <= time }
        guard var current = work else { return }
        if current.result == nil, let at = current.commitAt, at <= time { current.result = try commit(current) }
        work = current
        guard current.replyAt <= time else { return }
        work = nil
        // The old server did its work, but only for itself.
        let late: Result<Reply, BridgeFault> = current.job.request.body == .forget ? .success(.forgotten(1)) : .success(.recorded)
        let result = current.server == server ? current.result ?? .failure(.unavailable) : late
        if !current.fails, case .success(.forgotten) = result, let done = forgets[current.job.request.id] {
            covered = max(covered, done.order)
            owed = owed.filter { forgets[$0]!.order > covered }
        }
        if current.fails || time - current.startedAt >= 5000 { owed.remove(current.job.request.id) }
        if !current.fails, case .failure(.stale) = result { refusedByStore.insert(current.job.request.id) }
        mac.finish(current.job, current.fails ? .failure(.unavailable) : result, at: now)
    }

    private mutating func commit(_ work: Work) throws -> Result<Reply, BridgeFault> {
        let request = work.job.request
        switch request.body {
        case _ where work.server != server: return .failure(.unavailable)
        // The paired store checks each request's time budget just before it commits.
        case _ where paired && time - work.startedAt >= 3800: return .failure(.unavailable)
        case .observe(let frame):
            try require(frames[frame.id]?.pair == work.pair, "A frame was stored for another pair")
            if paired, frame.capturedAt <= cutoffs[work.pair] ?? -.infinity { return .failure(.stale) }
            rows[work.pair, default: [:]][frame.id] = frame.capturedAt
            try checkErased()
            return .success(.recorded)
        case .ask:
            let quotes = (rows[work.pair] ?? [:]).keys.prefix(6).map(\.uuidString).joined(separator: " ")
            return .success(.answer(try Answer(text: "Seen: \(quotes)", finding: .unknown)))
        case .forget:
            if paired, let count = receipts[request.id] { return .success(.forgotten(count)) }
            let erased = rows[work.pair] ?? [:]
            owed.remove(request.id)
            ran.insert(request.id)
            if let forget = forgets[request.id] {
                // One the phone gave up on may still run late, but not after a newer one finished.
                let limit = abandoned.contains(request.id) && !left.contains(request.id) ? erasedBefore[work.pair] ?? .max : forget.order
                for id in erased.keys where finished[id] != nil && limit >= forget.order {
                    try require(frames[id]!.order < limit, "A forget erased a newer confirmed frame")
                }
            }
            cutoffs[work.pair] = max(cutoffs[work.pair] ?? -.infinity, request.sentAt, erased.values.max() ?? -.infinity)
            receipts[request.id] = erased.count
            rows[work.pair] = [:]
            return .success(.forgotten(erased.count))
        case .consent: return .failure(.invalid)
        }
    }

    private func checkErased() throws {
        for (pair, limit) in erasedBefore {
            for id in (rows[pair] ?? [:]).keys {
                try require(frames[id]!.order > limit, "Erased evidence is stored again")
            }
        }
    }
}

struct InterleavingTests {
    /// Two seeds once failed because of this test, not the bridge. 31548 mixed up two phones. 40731 still expected
    /// a forget the Mac had just reported as failed.
    @Test(arguments: Array(1...240) + [31548, 40731]) func `no interleaving brings evidence back`(seed: Int) async throws {
        // Every mix of an ordered or unordered channel with the older or the paired store.
        try await offPool {
            var world = Interleaving(seed: seed, ordered: seed % 2 == 0, paired: seed % 4 < 2)
            try world.play()
        }
    }
}
