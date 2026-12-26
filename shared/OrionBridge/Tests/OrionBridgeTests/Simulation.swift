import Foundation
import Testing
@testable import OrionBridge

/// Runs a long simulation on its own threads. Tests with real actors and real time share this process, and a
/// simulation that held Swift's threads for seconds would make them time out.
func offPool<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
    try await withCheckedThrowingContinuation { done in
        simulations.addOperation { done.resume(with: Result(catching: work)) }
    }
}

private let simulations: OperationQueue = {
    let queue = OperationQueue()
    queue.qualityOfService = .utility
    queue.maxConcurrentOperationCount = max(ProcessInfo.processInfo.activeProcessorCount / 2, 2)
    return queue
}()

/// A simulation polls all the time, but a bridge polls only after an event or at the wake its session asked for.
/// So nothing may be due before that wake, or the app would act late or never. At the wake, the next one must be
/// later, or the bridge would spin.
enum WakeCheck {
    static func fault(in phone: PhoneSession, after output: PhoneSession.Output, at now: Moment, writable: Bool) -> String? {
        var early = phone
        let before = early.poll(at: moment(before: output.wake, now), writable: writable)
        guard before.frames.isEmpty, before.finished.isEmpty, early.status == phone.status else {
            return "The phone had work before its wake"
        }
        guard let wake = output.wake else { return nil }
        var due = phone
        guard let next = due.poll(at: Moment(instant: wake, wall: now.wall), writable: writable).wake, next <= wake else { return nil }
        return "The phone asked for a wake that has passed"
    }

    static func fault(in mac: MacSession, after output: MacSession.Output, at now: Moment) -> String? {
        var early = mac
        let before = early.poll(at: moment(before: output.wake, now))
        guard before.frames.isEmpty, before.start == nil, !before.cancelRunning, early.status == mac.status,
              early.remembered == mac.remembered else { return "The Mac had work before its wake" }
        guard let wake = output.wake else { return nil }
        var due = mac
        guard let next = due.poll(at: Moment(instant: wake, wall: now.wall)).wake, next <= wake else { return nil }
        return "The Mac asked for a wake that has passed"
    }

    private static func moment(before wake: ContinuousClock.Instant?, _ now: Moment) -> Moment {
        guard let wake else { return Moment(instant: now.instant + .seconds(3600), wall: now.wall) }
        return Moment(instant: max(now.instant, wake - .nanoseconds(1)), wall: now.wall)
    }
}

/// Both real state machines on a virtual clock and a channel that can lose, repeat and reorder frames.
/// The two wall clocks disagree by an hour.
struct Simulation {
    struct Packet { let at: Int; let toMac: Bool; let data: Data; let channel: Int }

    var phone: PhoneSession
    var mac: MacSession
    var random: SplitMix
    var loss = 0.0
    var repeats = 0.0
    var jitter = 0
    var storeDelay = 5
    var storeFails = false
    var writable = true
    /// How often the channel refuses a frame from the Mac. The Mac then does what `MacBridge` does.
    var refusal = 0.0
    private(set) var notices = 0
    var connected = false
    /// What the evidence store ran, in order.
    var jobs: [Request] = []
    var ran: [Request.Body] { jobs.map(\.body) }
    var ranIDs: [UUID] { jobs.map(\.id) }
    var results: [UUID: [Result<Reply, BridgeError>]] = [:]
    var sent: [Data] = []
    var replies: [Data] = []
    var cancelled = 0
    private(set) var time = 0
    private var channel = 0
    private var packets: [Packet] = []
    private var job: (MacSession.Job, at: Int)?
    private let origin = ContinuousClock.now
    static let wall: TimeInterval = 1_700_000_000

    init(phonePair: UUID = pairA, macPair: UUID = pairA, seed: UInt64 = 1,
         limits: BridgeLimits = BridgeLimits(labels: labels)) {
        phone = PhoneSession(pair: PairIdentity(phonePair), limits: limits, seed: seed)
        mac = MacSession(pair: PairIdentity(macPair), limits: limits)
        random = SplitMix(state: seed)
    }

    /// Moves the phone's wall clock, as a time correction would.
    var clockShift: TimeInterval = 0
    var now: Moment {
        Moment(instant: origin + .milliseconds(time), wall: Self.wall + Double(time) / 1000 + clockShift)
    }
    var macNow: Moment { Moment(instant: now.instant, wall: now.wall + 3600) }

    mutating func connect() {
        channel += 1
        connected = true
        phone.attach(at: now)
        mac.attach(at: macNow)
    }

    mutating func drop() {
        connected = false
        phone.detach(at: now)
        mac.detach(at: macNow)
    }

    mutating func carry(_ data: Data, toMac: Bool) {
        guard connected, Double.random(in: 0..<1, using: &random) >= loss else { return }
        for _ in 0..<(Double.random(in: 0..<1, using: &random) < repeats ? 2 : 1) {
            packets.append(Packet(at: time + 5 + Int.random(in: 0...jitter, using: &random), toMac: toMac,
                                  data: data, channel: channel))
        }
    }

    /// Advances in 5 ms steps.
    mutating func run(_ milliseconds: Int) {
        let end = time + milliseconds
        while true {
            let due = packets.filter { $0.at <= time }
            packets.removeAll { $0.at <= time }
            for packet in due where connected && packet.channel == channel {
                if packet.toMac { mac.receive(packet.data, at: macNow) } else { phone.receive(packet.data, at: now) }
            }
            if let (current, at) = job, at <= time {
                job = nil
                jobs.append(current.request)
                let reply: Reply = switch current.request.body {
                case .observe: .recorded
                case .ask(let question): .answer(try! Answer(text: question.text, finding: .unknown))
                case .forget: .forgotten(1)
                case .consent(let scopes): .sharing(scopes)
                }
                mac.finish(current, storeFails ? .failure(.unavailable) : .success(reply), at: macNow)
            }
            let fromPhone = phone.poll(at: now, writable: connected && writable)
            if let fault = WakeCheck.fault(in: phone, after: fromPhone, at: now, writable: connected && writable) {
                Issue.record("\(fault) at \(time) ms")
            }
            for data in fromPhone.frames {
                sent.append(data)
                carry(data, toMac: true)
            }
            for item in fromPhone.finished { results[item.id, default: []].append(item.result) }
            let fromMac = mac.poll(at: macNow)
            if let fault = WakeCheck.fault(in: mac, after: fromMac, at: macNow) { Issue.record("\(fault) at \(time) ms") }
            if fromMac.notice { notices += 1 }
            if fromMac.cancelRunning { cancelled += 1 }
            var missed = false
            for data in fromMac.frames {
                if refusal > 0, Double.random(in: 0..<1, using: &random) < refusal { missed = true; continue }
                replies.append(data)
                carry(data, toMac: false)
            }
            if missed, fromMac.notice { _ = mac.missedNotice(at: macNow) }
            if let next = fromMac.start {
                precondition(job == nil, "Jobs overlapped")
                job = (next, time + storeDelay)
            }
            guard time < end else { return }
            time += 5
        }
    }

    mutating func share(_ scopes: Set<SharingScope> = [.observations, .questions]) throws {
        mac.setAccepting([.observations, .questions])
        connect()
        run(50)
        _ = try phone.setSharing(scopes, id: UUID(), at: now)
        run(50)
    }

    @discardableResult
    mutating func observe(id: UUID = UUID()) throws -> UUID {
        try phone.share(observation(at: now.wall, id: id), at: now)
        return id
    }

    @discardableResult
    mutating func ask(_ text: String = "Where is the cup?") throws -> UUID {
        let id = UUID()
        try phone.ask(Question(text), id: id, at: now)
        return id
    }

    @discardableResult
    mutating func forget() throws -> UUID {
        let id = UUID()
        try phone.forget(id: id, at: now)
        return id
    }

    func sent(_ kind: String) -> Int {
        sent.count { String(decoding: $0, as: UTF8.self).contains("\"kind\":\"\(kind)\"") }
    }
}
