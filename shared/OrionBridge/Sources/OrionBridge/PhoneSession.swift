import Foundation

public enum BridgeError: Error, Equatable, Sendable {
    case notConnected
    /// The owner has not turned this on, or the Mac has not accepted it.
    case notShared(SharingScope)
    /// The frame was captured before sharing began or is too old to be live.
    case notLive
    /// The detector label is outside the vocabulary given to this session.
    case unsupportedLabel
    case tooManyPending
    /// A newer sharing choice or a forget replaced this request.
    case superseded
    case timedOut
    case disconnected
    case cancelled
    case rejected(BridgeFault)
}

public struct PhoneBridgeStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, connecting, ready, reconnecting
        case refused(BridgeRefusal)
    }

    public internal(set) var phase = Phase.idle
    /// What the owner turned on.
    public internal(set) var requested: Set<SharingScope> = []
    /// What the Mac also accepts. Only these leave the phone.
    public internal(set) var active: Set<SharingScope> = []
    public internal(set) var recorded = 0
    /// The latest frame the Mac confirmed since the last forget.
    public internal(set) var lastRecorded: UUID?
    /// Frames replaced by newer ones, refused or not confirmed in time.
    public internal(set) var dropped = 0
}

/// Spreads retries. The seed lets a failing simulation repeat exactly.
struct SplitMix: RandomNumberGenerator, Sendable {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The phone's protocol rules with no I/O, clock or concurrency. Time and channel state arrive as arguments.
struct PhoneSession {
    struct Output {
        var frames: [Data] = []
        var finished: [(id: UUID, result: Result<Reply, BridgeError>)] = []
        var wake: ContinuousClock.Instant?
    }

    private struct Pending {
        var request: Request
        let deadline: ContinuousClock.Instant
        var nextSend: ContinuousClock.Instant
        var attempts = 0
        var fault: BridgeFault?
        /// The ID the caller waits for. A choice can be asked again under another one.
        let caller: UUID
        /// What every notice since this choice was sent still allowed. Its reply may be older than any of them.
        var noticed: Set<SharingScope>?
        /// Nobody waits for the result.
        var quiet = false
        var isObservation: Bool { request.body.scope == .observations }
        var isConsent: Bool { if case .consent = request.body { true } else { false } }

        init(_ request: Request, deadline: ContinuousClock.Instant, nextSend: ContinuousClock.Instant, quiet: Bool = false) {
            self.request = request
            self.deadline = deadline
            self.nextSend = nextSend
            self.quiet = quiet
            caller = request.id
        }
    }

    private struct Greeting {
        let deadline: ContinuousClock.Instant
        var nextSend: ContinuousClock.Instant
        var attempts = 0
        /// The same as for a choice. The welcome may be older than a notice that overtook it.
        var noticed: Set<SharingScope>?
    }

    private let pair: PairIdentity
    private let limits: BridgeLimits
    private(set) var status = PhoneBridgeStatus()
    private var session = UUID()
    private var greeting: Greeting?
    private var graceEnds: ContinuousClock.Instant?
    private var window = 1
    private var sequence = 0
    /// The owner's latest choice keeps one sequence number, so repeating it cannot undo a newer one.
    private var consentSequence = 0
    private var consentConfirmed = true
    private var nextConsentCheck: ContinuousClock.Instant?
    /// The Mac may accept more than the phone believes. Only a reply to a new question can show that.
    private var asksAgain = false
    /// A question was cancelled or timed out after it was sent, so the Mac may still have it waiting.
    private var abandoned = false
    /// Only frames captured after both of these may leave. Nothing resets the second one, so a clock
    /// that moves back cannot reopen an erased period.
    private var observingSince: TimeInterval?
    private var forgottenAt = -TimeInterval.infinity
    /// The newest capture time offered to the Mac. The clock can move back before a forget.
    private var newestShared = -TimeInterval.infinity
    private var pending: [Pending] = []
    private var random: SplitMix
    private var output = Output()

    /// Requests held, sent or not.
    var outstanding: Int { pending.count }

    init(pair: PairIdentity, limits: BridgeLimits, seed: UInt64 = .random(in: .min ... .max)) {
        self.pair = pair
        self.limits = limits
        random = SplitMix(state: seed)
    }

    // MARK: Channel

    /// A reconnect inside the grace period keeps the owner's choice and any typed request.
    mutating func attach(at now: Moment) {
        expire(at: now)
        session = UUID()
        graceEnds = nil
        greeting = Greeting(deadline: now.instant + limits.handshake, nextSend: now.instant)
        status.phase = .connecting
        status.active = []
        asksAgain = false
        // A replacement link can arrive before the old one reports that it closed.
        dropObservations()
        for index in pending.indices {
            pending[index].attempts = 0
            pending[index].nextSend = now.instant
        }
    }

    mutating func detach(at now: Moment, sayingGoodbye: Bool = false) {
        guard status.phase == .connecting || status.phase == .ready else { return }
        if sayingGoodbye { emit(.bye) }
        greeting = nil
        graceEnds = now.instant + limits.reconnectGrace
        status.phase = .reconnecting
        status.active = []
        // Live frames are never replayed after a gap.
        dropObservations()
    }

    /// The owner disconnected, left the screen or changed the pair. Nothing carries over.
    mutating func end() {
        if status.phase == .connecting || status.phase == .ready { emit(.bye) }
        stop(.idle, failing: .disconnected)
    }

    private mutating func stop(_ phase: PhoneBridgeStatus.Phase, failing error: BridgeError) {
        greeting = nil
        graceEnds = nil
        status.phase = phase
        status.requested = []
        status.active = []
        observingSince = nil
        consentConfirmed = true
        asksAgain = false
        dropObservations()
        for item in pending { finish(item, .failure(error)) }
        pending = []
    }

    // MARK: Owner actions

    /// Turning something off takes effect before this returns, connected or not. Turning something
    /// on needs a live connection. Returns false when no confirmation will follow.
    mutating func setSharing(_ scopes: Set<SharingScope>, id: UUID, at now: Moment) throws(BridgeError) -> Bool {
        let added = scopes.subtracting(status.requested)
        guard added.isEmpty || status.phase == .ready else { throw .notConnected }
        status.requested = scopes
        status.active.formIntersection(scopes)
        if added.contains(.observations) { observingSince = now.wall }
        if !scopes.contains(.observations) {
            observingSince = nil
            dropObservations()
        }
        discard(.superseded) { if case .consent = $0 { true } else { false } }
        if !scopes.contains(.questions) { discard(.notShared(.questions)) { $0.scope == .questions } }
        switch status.phase {
        case .idle, .refused: return false
        case .connecting, .ready, .reconnecting: break
        }
        enqueue(.consent(scopes), id: id, for: limits.controlDeadline, at: now)
        abandoned = false
        consentSequence = sequence
        consentConfirmed = false
        return true
    }

    /// Keeps the newest frames. A slow link drops older unsent frames instead of building a backlog.
    mutating func share(_ observation: Observation, at now: Moment) throws(BridgeError) {
        guard status.phase == .ready else { throw .notConnected }
        guard status.active.contains(.observations), let observingSince else { throw .notShared(.observations) }
        guard observation.objects.allSatisfy({ limits.labels.contains($0.label) }) else { throw .unsupportedLabel }
        guard observation.capturedAt > max(observingSince, forgottenAt),
              (0...limits.liveWindow).contains(now.wall - observation.capturedAt) else { throw .notLive }
        newestShared = max(newestShared, observation.capturedAt)
        // The frame's own ID is the request ID, so sharing one frame twice is still one request.
        guard !pending.contains(where: { $0.request.id == observation.id }) else { return }
        let unsent = pending.indices.filter { pending[$0].isObservation && pending[$0].attempts == 0 }
        if unsent.count >= limits.observationsQueued {
            pending.remove(at: unsent[0])
            status.dropped += 1
        }
        enqueue(.observe(observation), id: observation.id, for: limits.observationDeadline, at: now)
    }

    mutating func ask(_ question: Question, id: UUID, at now: Moment) throws(BridgeError) {
        guard status.phase == .ready else { throw .notConnected }
        guard status.active.contains(.questions) else { throw .notShared(.questions) }
        guard pending.count(where: { $0.request.body.scope == .questions }) < limits.questionsPending else {
            throw .tooManyPending
        }
        enqueue(.ask(question), id: id, for: limits.questionDeadline, at: now)
    }

    /// Erasure needs no sharing permission. It can only remove what this pair shared earlier.
    mutating func forget(id: UUID, at now: Moment) throws(BridgeError) {
        guard status.phase == .ready else { throw .notConnected }
        guard !pending.contains(where: { $0.request.body == .forget && !$0.quiet }) else { throw .tooManyPending }
        // One forget at a time. This one covers everything the unattended one did.
        pending.removeAll { $0.request.body == .forget }
        dropObservations()
        // An answer already on its way could quote what this erases.
        discard(.superseded) { $0.scope == .questions }
        abandoned = false  // The Mac drops the older questions when this arrives.
        status.lastRecorded = nil
        // A frame captured earlier and shared later would restore what this erases.
        // The Mac and its store use the same time, so all three refuse the same frames.
        forgottenAt = max(forgottenAt, now.wall, newestShared)
        enqueue(.forget, id: id, for: limits.controlDeadline, at: now, sentAt: forgottenAt)
    }

    mutating func cancel(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.caller == id }) else { return }
        guard pending[index].request.body.scope == nil else {
            let item = pending.remove(at: index)
            if item.attempts > 0 { abandoned = true }
            return finish(item, .failure(.cancelled))
        }
        // Only the wait is cancelled. The Mac must still learn a choice and still erase.
        finish(pending[index], .failure(.cancelled))
        pending[index].quiet = true
    }

    private mutating func enqueue(_ body: Request.Body, id: UUID, for time: Duration, at now: Moment,
                                  sentAt: TimeInterval? = nil) {
        sequence += 1
        let request = Request(id: id, sequence: sequence, sentAt: sentAt ?? now.wall, body: body,
                              renumbers: body.scope == .questions)
        pending.append(Pending(request, deadline: now.instant + time, nextSend: now.instant))
    }

    private mutating func dropObservations() {
        let before = pending.count
        pending.removeAll(where: \.isObservation)
        status.dropped += before - pending.count
    }

    private mutating func discard(_ error: BridgeError, where matches: (Request.Body) -> Bool) {
        for item in pending where matches(item.request.body) { finish(item, .failure(error)) }
        pending.removeAll { matches($0.request.body) }
    }

    private mutating func finish(_ item: Pending, _ result: Result<Reply, BridgeError>) {
        guard !item.quiet else { return }
        guard item.isObservation else {
            output.finished.append((item.caller, result))
            return
        }
        if case .success = result {
            status.recorded += 1
            status.lastRecorded = item.request.id
        } else {
            status.dropped += 1
        }
    }

    // MARK: Mac replies

    /// The Mac can only confirm, answer or withdraw. No message from it starts capture or sharing.
    mutating func receive(_ data: Data, at now: Moment) {
        guard let frame = try? Frame.decoded(data), frame.session == session,
              status.phase == .connecting || status.phase == .ready else { return }
        switch frame.message {
        case .welcome(let scopes, let offered):
            guard status.phase == .connecting else { return }
            let noticed = greeting?.noticed ?? scopes
            greeting = nil
            window = min(max(offered, 1), limits.window)
            status.phase = .ready
            activate(scopes.intersection(noticed))
            asksAgain = !scopes.isSubset(of: noticed)
        case .refuse(let reason):
            guard status.phase == .connecting else { return }
            stop(.refused(reason), failing: .disconnected)
        case .bye:
            stop(.refused(.endedByMac), failing: .disconnected)
        case .scopes(let scopes):
            notice(scopes)
        case .ack(let id):
            // Received, not finished. Ask again later in case the result is lost.
            guard let index = pending.firstIndex(where: { $0.request.id == id }) else { return }
            pending[index].nextSend = now.instant + limits.maxRetry
        case .result(let id, let reply):
            guard let index = pending.firstIndex(where: { $0.request.id == id }),
                  reply.fits(pending[index].request.body) else { return }
            var item = pending.remove(at: index)
            if case .sharing(let scopes) = reply {
                let (noticed, asking) = (item.noticed ?? scopes, asksAgain)
                notice(scopes)
                asksAgain = asking  // Only a notice from after this question still needs an answer.
                guard scopes.intersection(status.requested).isSubset(of: noticed) else {
                    // A narrower notice came in the meantime. Which of the two is newer is unknown, so ask again.
                    item.request = Request(id: UUID(), sequence: item.request.sequence, sentAt: now.wall, body: item.request.body)
                    item.attempts = 0
                    item.nextSend = now.instant
                    return pending.insert(item, at: 0)
                }
                consentConfirmed = true
                activate(scopes)
            }
            finish(item, .success(reply))
        case .fault(let id, let fault):
            guard let index = pending.firstIndex(where: { $0.request.id == id }) else { return }
            if fault.isRetryable {
                pending[index].fault = fault
                pending[index].nextSend = now.instant + backoff(after: pending[index].attempts)
                return
            }
            let item = pending.remove(at: index)
            if fault == .notPermitted, let scope = item.request.body.scope { status.active.remove(scope) }
            finish(item, .failure(.rejected(fault)))
        case .hello, .request:
            break
        }
    }

    /// Something the Mac said, of unknown age. The channel may have delayed or repeated it, so it can end sharing
    /// but not start it. The reply to a question asked after it can.
    private mutating func notice(_ scopes: Set<SharingScope>) {
        let noticed = (greeting?.noticed ?? scopes).intersection(scopes)
        greeting?.noticed = noticed
        for index in pending.indices where pending[index].isConsent && pending[index].attempts > 0 {
            pending[index].noticed = (pending[index].noticed ?? scopes).intersection(scopes)
        }
        guard status.phase == .ready else { return }
        if !scopes.intersection(status.requested).isSubset(of: status.active) { asksAgain = true }
        activate(scopes.intersection(status.active))
    }

    private mutating func activate(_ scopes: Set<SharingScope>) {
        status.active = scopes.intersection(status.requested)
        if !status.active.contains(.observations) { dropObservations() }
        if !status.active.contains(.questions) { discard(.notShared(.questions)) { $0.scope == .questions } }
    }

    // MARK: Output

    private mutating func expire(at now: Moment) {
        if let greeting, greeting.deadline <= now.instant { stop(.refused(.noResponse), failing: .disconnected) }
        if let graceEnds, graceEnds <= now.instant { stop(.idle, failing: .disconnected) }
        for item in pending where item.deadline <= now.instant {
            finish(item, .failure(item.fault.map(BridgeError.rejected) ?? .timedOut))
            if item.attempts > 0, item.request.body.scope == .questions { abandoned = true }
        }
        pending.removeAll { $0.deadline <= now.instant }
    }

    /// Repeats the owner's choice while the Mac has not confirmed it or accepts less. Either side's
    /// last message can be lost when a buffer is full, and neither would otherwise find out.
    private mutating func checkConsent(at now: Moment) {
        guard status.phase == .ready, !consentConfirmed || status.active != status.requested else {
            nextConsentCheck = nil
            asksAgain = false
            return
        }
        guard !pending.contains(where: \.isConsent) else {
            nextConsentCheck = nil
            return
        }
        if !asksAgain {
            guard let due = nextConsentCheck else {
                nextConsentCheck = now.instant + limits.consentCheck
                return
            }
            guard due <= now.instant else { return }
        }
        asksAgain = false
        nextConsentCheck = nil
        let request = Request(id: UUID(), sequence: consentSequence, sentAt: now.wall, body: .consent(status.requested))
        pending.append(Pending(request, deadline: now.instant + limits.controlDeadline, nextSend: now.instant, quiet: true))
    }

    /// The Mac drops older waiting questions when it gets a newer choice, and the phone repeats those still
    /// wanted. So the same choice again keeps cancelled questions from delaying the next one. Requests that
    /// have not left yet get later numbers, or the Mac would refuse a frame as older than the choice.
    private mutating func dropAbandoned(at now: Moment) {
        defer { abandoned = false }
        guard abandoned, status.phase == .ready else { return }
        pending.removeAll { $0.isConsent && $0.quiet }
        let unsent = pending.filter { $0.attempts == 0 }
        pending.removeAll { $0.attempts == 0 }
        enqueue(.consent(status.requested), id: UUID(), for: limits.controlDeadline, at: now)
        pending[pending.count - 1].quiet = true
        consentSequence = sequence
        for var item in unsent {
            sequence += 1
            item.request.sequence = sequence
            if case .consent = item.request.body { consentSequence = sequence }
            pending.append(item)
        }
    }

    mutating func poll(at now: Moment, writable: Bool) -> Output {
        expire(at: now)
        dropAbandoned(at: now)
        checkConsent(at: now)
        var wakes = pending.map(\.deadline) + [greeting?.deadline, graceEnds, nextConsentCheck].compactMap(\.self)
        var blocked = false

        if var hello = greeting {
            if hello.nextSend <= now.instant {
                if writable {
                    emit(.hello(pair: pair.proof, scopes: status.requested))
                    hello.attempts += 1
                    hello.nextSend = now.instant + backoff(after: hello.attempts)
                    greeting = hello
                } else {
                    blocked = true
                }
            }
            wakes.append(hello.nextSend)
        }

        if status.phase == .ready {
            var inFlight = pending.count { $0.attempts > 0 }
            var observationsInFlight = pending.count { $0.attempts > 0 && $0.isObservation }
            // A forget that has to be retried would erase a newer frame, so newer work waits for its result.
            let forgetting = pending.contains { $0.request.body == .forget }
            for index in pending.indices {
                if forgetting, pending[index].request.body.scope != nil { continue }
                // A choice or forget never waits for a slot. It can free the ones that others hold.
                if pending[index].attempts == 0, pending[index].request.body.scope != nil {
                    guard inFlight < window,
                          !pending[index].isObservation || observationsInFlight < limits.observationsInFlight
                    else { continue }  // A reply frees a slot and polls again.
                }
                if pending[index].nextSend <= now.instant {
                    guard writable else { blocked = true; continue }
                    if pending[index].attempts == 0 {
                        inFlight += 1
                        if pending[index].isObservation { observationsInFlight += 1 }
                    }
                    if pending[index].request.renumbers, pending[index].request.sequence < consentSequence {
                        // Still wanted. The Mac refuses the old number, which a cancelled question has too.
                        sequence += 1
                        pending[index].request.sequence = sequence
                    }
                    // Whatever arrived before the first copy left is older than any reply to it.
                    if pending[index].attempts == 0 { pending[index].noticed = nil }
                    pending[index].attempts += 1
                    pending[index].nextSend = now.instant + backoff(after: pending[index].attempts)
                    emit(.request(pending[index].request))
                }
                wakes.append(pending[index].nextSend)
            }
        }

        defer { output = Output() }
        output.wake = wakes.filter { $0 > now.instant }.min()
        if blocked {
            let retry = now.instant + .milliseconds(50)
            output.wake = min(output.wake ?? retry, retry)
        }
        return output
    }

    private mutating func emit(_ message: Message) {
        // Every phone message has bounded fields, so it always fits in one frame.
        guard let data = try? Frame(session: session, message: message).encoded() else {
            assertionFailure("A bounded phone message exceeded one frame")
            return
        }
        output.frames.append(data)
    }

    private mutating func backoff(after attempts: Int) -> Duration {
        let doubled = limits.firstRetry * (1 << min(max(attempts - 1, 0), 4))
        return min(doubled, limits.maxRetry) * Double.random(in: 0.75...1.25, using: &random)
    }
}
