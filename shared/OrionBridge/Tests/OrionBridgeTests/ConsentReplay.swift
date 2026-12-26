import Foundation
@testable import OrionBridge

/// Replays one phone, one Mac and one evidence store on a virtual clock. Every delay, loss and repeat is
/// scripted, and the store keeps its rows when the Mac app restarts. Nothing here opens a socket.
struct ConsentReplay {
    /// `today` follows the memory-only server: forget deletes every row for the pair and remembers nothing.
    /// `contract` follows receipts/bridge/persistence-contract.md: it also runs each forget ID once and refuses
    /// frames captured at or before the latest forget.
    enum StoreRules { case today, contract }

    private struct Work { let job: MacSession.Job; let commitAt: Int; let replyAt: Int; var result: Result<Reply, BridgeFault>? }
    private struct Packet { let at: Int; let toMac: Bool; let data: Data; let link: Int }

    let rules: StoreRules
    var phone: PhoneSession
    var mac: MacSession
    /// Delivery times in ms for one message. Empty means lost. Two values mean delivered twice.
    var route: (_ message: Message, _ toMac: Bool) -> [Int] = { _, _ in [5] }
    var commitDelay = 5
    /// False while the phone's send buffer is full.
    var writable = true
    /// Moves the phone's wall clock, as a time correction would.
    var clockShift: TimeInterval = 0
    /// Time between the commit and the store's reply.
    var replyDelay = 0

    private(set) var time = 0
    private(set) var rows: [UUID: TimeInterval] = [:]
    private(set) var commits: [(id: UUID, at: Int)] = []
    private(set) var runs = 0
    private(set) var confirmed: Set<UUID> = []
    private(set) var results: [UUID: Result<Reply, BridgeError>] = [:]
    private(set) var consentEnded: Int?
    private(set) var phoneSession: UUID?
    private var cutoff = -TimeInterval.infinity
    private var forgets: [UUID: Int] = [:]
    private var work: Work?
    private var orphans: [(request: Request, at: Int)] = []
    private var packets: [Packet] = []
    private var link = 0
    private var connected = false
    private let origin = ContinuousClock.now
    private static let both: Set<SharingScope> = [.observations, .questions]

    init(_ rules: StoreRules, accepting: Set<SharingScope> = [.observations, .questions]) throws {
        self.rules = rules
        let limits = BridgeLimits(labels: labels)
        phone = PhoneSession(pair: PairIdentity(pairA), limits: limits, seed: 1)
        mac = MacSession(pair: PairIdentity(pairA), limits: limits)
        mac.setAccepting(accepting)
        connect()
        run(50)
        try share(Self.both)
        run(50)
    }

    var now: Moment { Moment(instant: origin + .milliseconds(time), wall: 1_700_000_000 + Double(time) / 1000 + clockShift) }

    // MARK: Script

    mutating func connect() {
        link += 1
        connected = true
        phone.attach(at: now)
        mac.attach(at: now)
    }

    mutating func share(_ scopes: Set<SharingScope>) throws {
        _ = try phone.setSharing(scopes, id: UUID(), at: now)
    }

    mutating func revoke() throws {
        consentEnded = time
        try share([])
    }

    mutating func observe() throws -> UUID {
        let frame = try observation(at: now.wall)
        try phone.share(frame, at: now)
        return frame.id
    }

    mutating func ask() throws -> UUID {
        let id = UUID()
        try phone.ask(Question("Where is the cup?"), id: id, at: now)
        return id
    }

    mutating func forget() throws -> UUID {
        let id = UUID()
        try phone.forget(id: id, at: now)
        return id
    }

    /// The Mac app quits. A request the store already has still commits. Consent on the Mac is gone.
    mutating func restartMac(accepting: Set<SharingScope>) {
        if let work, work.result == nil { orphans.append((work.job.request, work.commitAt)) }
        work = nil
        packets = []
        connected = false
        consentEnded = time
        phone.detach(at: now)
        mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        mac.setAccepting(accepting)
    }

    /// A faulty phone sends a frame its own rules would refuse.
    mutating func inject(id: UUID = UUID(), capturedAt: TimeInterval, sequence: Int) throws {
        guard let phoneSession else { return }
        let request = Request(id: id, sequence: sequence, sentAt: now.wall,
                              body: .observe(try observation(at: capturedAt, id: id)))
        mac.receive(try Frame(session: phoneSession, message: .request(request)).encoded(), at: now)
    }

    // MARK: Clock

    mutating func run(_ milliseconds: Int) {
        let end = time + milliseconds
        while true {
            step()
            guard time < end else { return }
            time += 5
        }
    }

    private mutating func step() {
        let due = packets.filter { $0.at <= time }
        packets.removeAll { $0.at <= time }
        for packet in due where connected && packet.link == link {
            if packet.toMac { mac.receive(packet.data, at: now) } else { phone.receive(packet.data, at: now) }
            if let id = phone.status.lastRecorded { confirmed.insert(id) }
        }
        for orphan in orphans where orphan.at <= time { _ = apply(orphan.request) }
        orphans.removeAll { $0.at <= time }
        if var current = work {
            if current.result == nil, current.commitAt <= time { current.result = apply(current.job.request) }
            work = current
            if let result = current.result, current.replyAt <= time {
                work = nil
                mac.finish(current.job, result, at: now)
            }
        }
        let fromPhone = phone.poll(at: now, writable: connected && writable)
        for item in fromPhone.finished { results[item.id] = item.result }
        for data in fromPhone.frames { carry(data, toMac: true) }
        let fromMac = mac.poll(at: now)
        if fromMac.cancelRunning, rules == .contract, let current = work, current.result == nil {
            work = nil
            mac.finish(current.job, .failure(.unavailable), at: now)
        }
        for data in fromMac.frames { carry(data, toMac: false) }
        if let job = fromMac.start {
            runs += 1
            work = Work(job: job, commitAt: time + commitDelay, replyAt: time + commitDelay + replyDelay)
        }
    }

    private mutating func carry(_ data: Data, toMac: Bool) {
        guard connected, let frame = try? Frame.decoded(data) else { return }
        if toMac { phoneSession = frame.session }
        for delay in route(frame.message, toMac) {
            packets.append(Packet(at: time + delay, toMac: toMac, data: data, link: link))
        }
    }

    // MARK: Store

    private mutating func apply(_ request: Request) -> Result<Reply, BridgeFault> {
        switch request.body {
        case .observe(let frame):
            if rules == .contract, frame.capturedAt <= cutoff { return .failure(.stale) }
            if rows.updateValue(frame.capturedAt, forKey: frame.id) == nil { commits.append((frame.id, time)) }
            return .success(.recorded)
        case .ask:
            return .success(.answer(try! answer()))
        case .forget:
            if rules == .contract {
                if let count = forgets[request.id] { return .success(.forgotten(count)) }
                cutoff = max(cutoff, request.sentAt)
            }
            let before = rows.count
            rows = [:]
            forgets[request.id] = before
            return .success(.forgotten(before))
        case .consent:
            return .failure(.invalid)
        }
    }

    // MARK: Measurements

    /// Commits after the owner's consent ended, and how long after the last one came.
    var lateCommits: Int { consentEnded.map { end in commits.count { $0.at > end } } ?? 0 }
    var lateBy: Int { consentEnded.map { max(0, (commits.last?.at ?? 0) - $0) } ?? 0 }
    var unconfirmedRows: Int { rows.keys.count { !confirmed.contains($0) } }
}

extension Message {
    var isObserve: Bool { if case .request(let request) = self { request.body.scope == .observations } else { false } }
    var isConsent: Bool { if case .request(let request) = self, case .consent = request.body { true } else { false } }
    var isForget: Bool { if case .request(let request) = self { request.body == .forget } else { false } }
    var isScopes: Bool { if case .scopes = self { true } else { false } }
    var isForgotten: Bool { if case .result(_, .forgotten) = self { true } else { false } }
    var isReceipt: Bool {
        switch self {
        case .ack, .result: true
        default: false
        }
    }
}
