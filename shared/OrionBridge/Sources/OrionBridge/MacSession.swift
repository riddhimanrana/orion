import Foundation

public struct MacBridgeStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, waiting, ready
        case refused(BridgeRefusal)
    }

    public internal(set) var phase = Phase.idle
    /// What the person at the Mac turned on.
    public internal(set) var accepting: Set<SharingScope> = []
    /// What the phone's owner turned on.
    public internal(set) var offered: Set<SharingScope> = []
    public internal(set) var recorded = 0
    public internal(set) var answered = 0

    public var active: Set<SharingScope> { accepting.intersection(offered) }
}

/// The Mac's protocol rules with no I/O. It runs one evidence job at a time, in arrival order.
struct MacSession {
    struct Job: Sendable {
        let request: Request
        /// Distinguishes two runs of a retried request.
        let run: Int
    }

    struct Output {
        var frames: [Data] = []
        /// One of the frames says what the Mac now accepts.
        var notice = false
        var start: Job?
        var cancelRunning = false
        var wake: ContinuousClock.Instant?
    }

    private struct Waiting {
        let request: Request
        /// The session that last sent it, which may have ended. Sequence numbers mean nothing in another one.
        var session: UUID?
    }

    private struct Running {
        let job: Job
        var session: UUID?
        let deadline: ContinuousClock.Instant
        var expired = false
    }

    private struct Known {
        /// Compares retries without keeping the phone's question or observation.
        let content: Int
        var reply: Reply?
        var expires: ContinuousClock.Instant?
    }

    private let pair: PairIdentity
    private let limits: BridgeLimits
    private(set) var status = MacBridgeStatus()
    private var session: UUID?
    /// Sessions that ended here. The phone makes a new ID for each channel, so none of these can return.
    private var retired: [UUID] = []
    private var consentSequence = 0
    private var forgetSequence = 0
    /// The latest forget this session finished. An older one arriving later could only erase newer frames.
    private var finishedForget = 0
    /// The latest frame this session accepted. The phone sends none until it has the result of its forget.
    private var frameSequence = 0
    /// The newest waiting frame that a newer one replaced. The phone was told it is stale.
    private var replacedFrame = 0
    /// Phone time of this pair's latest forget. No reconnect or end clears it, because the stored
    /// history outlives them all. Sequence numbers restart with a new phone session, so they cannot do this.
    private var forgetSentAt = -TimeInterval.infinity
    /// Set when a session is lost. Only the paired phone's greeting clears it.
    private var graceEnds: ContinuousClock.Instant?
    /// The channel could not take the last notice. The phone does not know it missed one, so it cannot ask.
    private var noticeDue: ContinuousClock.Instant?
    private var runs = 0
    private var queue: [Waiting] = []
    private var running: Running?
    private var known: [UUID: Known] = [:]
    private var output = Output()

    /// Requests waiting for the store or in it.
    var outstanding: Int { queue.count + (running == nil ? 0 : 1) }
    var remembered: Int { known.count }

    init(pair: PairIdentity, limits: BridgeLimits) {
        self.pair = pair
        self.limits = limits
    }

    // MARK: Channel and owner actions

    mutating func attach(at now: Moment) {
        expire(at: now)
        reset(at: now)
        status.phase = .waiting
    }

    mutating func detach(at now: Moment, sayingGoodbye: Bool = false) {
        guard status.phase != .idle else { return }
        if sayingGoodbye, session != nil { emit(.bye) }
        reset(at: now)
    }

    /// The Mac owner's choice outlives a lost session by the same grace period as the phone's.
    private mutating func expire(at now: Moment) {
        guard let graceEnds, graceEnds <= now.instant else { return }
        self.graceEnds = nil
        status.accepting = []
    }

    /// Clears permission and queued work. Finished request IDs stay long enough to absorb a
    /// retry on the next channel. The erasure cutoff stays for good. So does a forget the Mac has accepted,
    /// because the phone may be gone and the evidence is still here.
    private mutating func reset(at now: Moment) {
        if let session {
            graceEnds = now.instant + limits.reconnectGrace
            retired = retired.suffix(limits.retiredSessions - 1) + [session]
        }
        session = nil
        consentSequence = 0
        forgetSequence = 0
        finishedForget = 0
        frameSequence = 0
        replacedFrame = 0
        noticeDue = nil
        status.phase = .idle
        status.offered = []
        for item in queue where item.request.body != .forget { known[item.request.id] = nil }
        queue.removeAll { $0.request.body != .forget }
    }

    mutating func end(at now: Moment) {
        if session != nil { emit(.bye) }
        reset(at: now)
        graceEnds = nil
        status.accepting = []
        let forgets = Set((queue.map(\.request) + [running?.job.request].compactMap(\.self))
            .filter { $0.body == .forget }.map(\.id))
        known = known.filter { forgets.contains($0.key) && $0.value.reply == nil }
        if let current = running, !current.expired, current.job.request.body != .forget {
            running?.expired = true
            output.cancelRunning = true
        }
    }

    /// What the old store did says nothing about the new one, so its late result and its remembered
    /// results are void. The slot stays taken until the old call returns. The erasure cutoff stays.
    mutating func replaceStore() {
        known = known.filter { $0.value.reply == nil }
        guard let current = running, !current.expired else { return }
        running?.expired = true
        output.cancelRunning = true
        let request = current.job.request
        if request.body == .forget {
            // Run it again first. If the phone had to retry, it could erase newer frames in the queue.
            queue.insert(Waiting(request: request, session: current.session), at: 0)
        } else {
            fail(request.id, .unavailable, in: current.session)
        }
    }

    mutating func setAccepting(_ scopes: Set<SharingScope>) {
        guard scopes != status.accepting else { return }
        status.accepting = scopes
        refuseQueuedWork()
        if status.phase == .ready { emitNotice() }
    }

    private mutating func emitNotice() {
        noticeDue = nil
        output.notice = true
        emit(.scopes(status.active))
    }

    /// The channel was full or refused a notice. Returns when to poll for the next one, which carries whatever
    /// is true by then.
    mutating func missedNotice(at now: Moment) -> ContinuousClock.Instant? {
        guard status.phase == .ready else { return nil }
        noticeDue = now.instant + limits.firstRetry
        return noticeDue
    }

    private func permits(_ request: Request) -> Bool {
        request.body.scope.map(status.active.contains) ?? true
    }

    private mutating func refuseQueuedWork() {
        for item in queue where !permits(item.request) { fail(item.request.id, .notPermitted) }
        queue = queue.filter { permits($0.request) }
    }

    /// Everything in the queue that needs a scope is from this session, because a reset removes it. A kept
    /// forget may not be.
    private mutating func refuse(_ scopes: Set<SharingScope>, before sequence: Int, with fault: BridgeFault = .stale) {
        let isOlder = { (item: Waiting) in
            item.request.body.scope.map(scopes.contains) == true && item.request.sequence < sequence
        }
        for item in queue where isOlder(item) { fail(item.request.id, fault) }
        queue.removeAll(where: isOlder)
    }

    // MARK: Phone requests

    mutating func receive(_ data: Data, at now: Moment) {
        expire(at: now)
        guard status.phase == .waiting || status.phase == .ready else { return }
        let frame: Frame
        do {
            frame = try Frame.decoded(data)
        } catch Frame.Failure.unsupportedVersion(let sender) {
            guard session == nil, !retired.contains(sender) else { return }
            emit(.refuse(.unsupportedVersion), to: sender)
            status.phase = .refused(.unsupportedVersion)
            return
        } catch {
            return  // Malformed input gets no reply, so its content never echoes.
        }
        guard !retired.contains(frame.session) else { return }

        if case .hello(let proof, let scopes) = frame.message {
            guard proof == pair.proof else {
                if session == nil {
                    emit(.refuse(.pairMismatch), to: frame.session)
                    status.phase = .refused(.pairMismatch)
                }
                return
            }
            if session == nil {
                session = frame.session
                graceEnds = nil
                status.phase = .ready
                status.offered = scopes
            }
            // A repeated greeting is answered again but cannot undo a later consent change.
            guard session == frame.session else { return }
            emit(.welcome(scopes: status.active, window: limits.window))
            return
        }

        guard session == frame.session else { return }
        switch frame.message {
        case .request(let request): receive(request, at: now)
        case .bye: reset(at: now)
        default: break
        }
    }

    private mutating func receive(_ request: Request, at now: Moment) {
        if case .consent(let scopes) = request.body {
            if request.sequence > consentSequence {
                consentSequence = request.sequence
                status.offered = scopes
                refuseQueuedWork()
                // The phone may have turned sharing off in between, and that message can be lost or replaced.
                refuse([.observations], before: request.sequence)
                // A waiting question may have been withdrawn the same way, or may still be wanted. The phone
                // repeats a busy one only if it still wants the answer.
                refuse([.questions], before: request.sequence, with: .busy)
            }
            emit(.result(request.id, .sharing(status.active)))
            return
        }
        guard permits(request) else { return emit(.fault(request.id, .notPermitted)) }
        if let seen = known[request.id] {
            if seen.content != request.body.hashValue {
                emit(.fault(request.id, .conflict))
            } else if let reply = seen.reply {
                emit(.result(request.id, reply))
            } else {
                adopt(request)
                emit(.ack(request.id))
            }
            return
        }
        if case .observe(let observation) = request.body {
            guard observation.id == request.id,
                  observation.objects.allSatisfy({ limits.labels.contains($0.label) }) else {
                return emit(.fault(request.id, .invalid))
            }
            // A frame sent before the phone's latest choice may belong to a period that has ended.
            guard request.sequence > max(forgetSequence, consentSequence, replacedFrame), observation.capturedAt > forgetSentAt,
                  (0...limits.liveWindow).contains(request.sentAt - observation.capturedAt) else {
                return emit(.fault(request.id, .stale))
            }
        }
        // A late copy of a question the phone cancelled looks like this. One it still wants comes under a new number.
        if case .ask = request.body, request.renumbers, request.sequence < consentSequence {
            return emit(.fault(request.id, .busy))
        }
        // The phone gives up its waiting questions when it forgets, so this is a late copy nobody waits for.
        if case .ask = request.body, request.sequence < forgetSequence { return emit(.fault(request.id, .stale)) }
        // A copy of the finished one may still be the phone asking again, until a newer frame shows it moved on.
        if request.body == .forget,
           request.sequence < finishedForget || request.sequence == finishedForget && frameSequence > finishedForget {
            return emit(.fault(request.id, .stale))
        }
        if request.body == .forget {
            // An older frame that arrives late or is still waiting must not restore what forget removes. The
            // phone has given up its older questions, so they must not take forget's place or delay it.
            forgetSequence = max(forgetSequence, request.sequence)
            forgetSentAt = max(forgetSentAt, request.sentAt)
            refuse([.observations, .questions], before: request.sequence)
        }
        if case .observe = request.body {
            // The phone never has more unfinished frames here than this, so it has given up the oldest. Keeping
            // that one would hold up questions and store a frame the phone counts as dropped.
            let frames = queue.filter { $0.request.body.scope == .observations }
            if frames.count >= limits.observationsInFlight {
                let oldest = frames.map(\.request.sequence).min() ?? 0
                replacedFrame = min(oldest, request.sequence)
                guard oldest < request.sequence else { return emit(.fault(request.id, .stale)) }
                refuse([.observations], before: oldest + 1)
            }
        }
        // Erasure is exempt from the memory limit so that heavy sharing can never block it.
        guard queue.count < limits.macQueue, known.count < limits.remembered || request.body == .forget else {
            return emit(.fault(request.id, .busy))
        }
        if case .observe = request.body { frameSequence = max(frameSequence, request.sequence) }
        known[request.id] = Known(content: request.body.hashValue)
        queue.append(Waiting(request: request, session: session))
        emit(.ack(request.id))
    }

    /// The phone reconnected and asked again for work that is still going, so the result goes to this session.
    private mutating func adopt(_ request: Request) {
        for index in queue.indices where queue[index].request.id == request.id { queue[index].session = session }
        if running?.job.request.id == request.id { running?.session = session }
        if request.body == .forget { forgetSequence = max(forgetSequence, request.sequence) }
    }

    // MARK: Evidence jobs

    mutating func finish(_ job: Job, _ result: Result<Reply, BridgeFault>, at now: Moment) {
        guard let running, running.job.run == job.run else { return }
        self.running = nil
        guard !running.expired else { return }
        switch result {
        case .success(let reply):
            if case .forgotten = reply {
                if running.session == session { finishedForget = max(finishedForget, job.request.sequence) }
                // The same goes for one that is already waiting, perhaps behind a newer frame.
                let isCovered = { (item: Waiting) in
                    item.request.body == .forget && item.session == running.session
                        && item.request.sequence < job.request.sequence
                }
                for item in queue where isCovered(item) { fail(item.request.id, .stale, in: item.session) }
                queue.removeAll(where: isCovered)
                // Remembered answers can quote erased evidence.
                known = known.filter { entry in if case .answer = entry.value.reply { false } else { true } }
            }
            known[job.request.id] = Known(content: job.request.body.hashValue, reply: reply,
                                          expires: now.instant + limits.duplicateMemory)
            if reply == .recorded { status.recorded += 1 }
            if case .answer = reply { status.answered += 1 }
            // After a reconnect the phone asks again, and its new session adopts the request.
            if running.session == session, permits(job.request) { emit(.result(job.request.id, reply)) }
        case .failure(let fault):
            fail(job.request.id, fault, in: running.session)
        }
    }

    private mutating func fail(_ id: UUID, _ fault: BridgeFault, in owner: UUID? = nil) {
        known[id] = nil
        if owner == nil || owner == session { emit(.fault(id, fault)) }
    }

    mutating func poll(at now: Moment) -> Output {
        expire(at: now)
        known = known.filter { $0.value.expires.map { $0 > now.instant } ?? true }
        if let current = running, !current.expired, current.deadline <= now.instant {
            // The slot stays taken until the store returns, so jobs never overlap.
            running?.expired = true
            output.cancelRunning = true
            fail(current.job.request.id, .unavailable, in: current.session)
        }
        if running == nil, !queue.isEmpty {
            runs += 1
            let next = queue.removeFirst()
            let job = Job(request: next.request, run: runs)
            running = Running(job: job, session: next.session, deadline: now.instant + limits.storeDeadline)
            output.start = job
        }
        if let noticeDue, noticeDue <= now.instant { emitNotice() }
        defer { output = Output() }
        output.wake = (known.values.compactMap(\.expires)
            + [running.flatMap { $0.expired ? nil : $0.deadline }, graceEnds, noticeDue].compactMap(\.self)).min()
        return output
    }

    private mutating func emit(_ message: Message, to recipient: UUID? = nil) {
        guard let target = recipient ?? session else { return }
        guard let data = try? Frame(session: target, message: message).encoded() else {
            assertionFailure("A bounded Mac message exceeded one frame")
            return
        }
        output.frames.append(data)
    }
}
