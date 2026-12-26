import Foundation

/// The phone's side of one paired session. Create one per active pair and keep it across reconnects.
///
/// Nothing is shared until `setSharing` succeeds. Local recall never depends on this type.
public actor PhoneBridge {
    /// A new stream for each observer, starting with the latest state. A slow reader sees only the newest.
    public nonisolated var statusUpdates: AsyncStream<PhoneBridgeStatus> { feed.stream() }
    public var status: PhoneBridgeStatus { session.status }

    private nonisolated let feed = StatusFeed<PhoneBridgeStatus>()
    private let limits: BridgeLimits
    private var session: PhoneSession
    private var published = PhoneBridgeStatus()
    private var link: BridgeLink?
    private var timer: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<Reply, any Error>] = [:]

    /// - Parameters:
    ///   - pairID: the active pair from the authenticated pairs endpoint.
    ///   - labels: the app's own detector vocabulary, `NetworkDetection.supportedLabels`.
    public init(pairID: UUID, labels: Set<String>) {
        self.init(pairID: pairID, limits: BridgeLimits(labels: labels))
    }

    init(pairID: UUID, limits: BridgeLimits) {
        self.limits = limits
        session = PhoneSession(pair: PairIdentity(pairID), limits: limits)
    }

    deinit {
        timer?.cancel()
        feed.finish()
    }

    /// Serves one open channel until it closes. Call again with a new link after a reconnect.
    /// Cancelling the task also stops it and tells the Mac. The owner's choice then lasts for the reconnect grace period.
    public func run(on link: BridgeLink) async {
        guard let frames = link.claim() else { return }
        self.link?.close()
        self.link = link
        session.attach(at: .now)
        pump()
        for await frame in frames {
            guard self.link === link else { return }
            session.receive(frame, at: .now)
            pump()
        }
        guard self.link === link else { return }
        // A cancelled task can leave its channel open, so the Mac would never hear that this side left.
        session.detach(at: .now, sayingGoodbye: Task.isCancelled)
        pump()
        self.link = nil
    }

    /// Ends sharing and forgets pending requests. Call on Disconnect, on background and when the pair changes.
    public func end() {
        session.end()
        pump()
        link?.close()
        link = nil
    }

    /// Records the owner's choice and returns what the Mac accepts. Removing a scope stops it
    /// immediately. The return only adds the Mac's confirmation. Cancelling the caller stops the wait, not
    /// the choice. A task that is already cancelled can remove a scope but not add one.
    @discardableResult
    public func setSharing(_ scopes: Set<SharingScope>) async throws -> Set<SharingScope> {
        if Task.isCancelled, !scopes.isSubset(of: session.status.requested) { throw BridgeError.cancelled }
        let id = UUID()
        guard try session.setSharing(scopes, id: id, at: .now) else {
            pump()
            return []
        }
        guard case .sharing(let accepted) = try await reply(to: id) else { throw BridgeError.disconnected }
        return accepted.intersection(session.status.requested)
    }

    /// Queues one live frame and returns. Watch `status.lastRecorded` for the Mac's confirmation.
    public func share(_ observation: Observation) throws {
        if Task.isCancelled { throw BridgeError.cancelled }
        try session.share(observation, at: .now)
        pump()
    }

    public func ask(_ question: Question) async throws -> Answer {
        if Task.isCancelled { throw BridgeError.cancelled }
        let id = UUID()
        try session.ask(question, id: id, at: .now)
        guard case .answer(let answer) = try await reply(to: id) else { throw BridgeError.disconnected }
        return answer
    }

    /// Erases what this pair shared with the Mac. The phone's own history is separate.
    /// Questions still waiting fail with `superseded`, because their answers could quote what this erases.
    /// Cancelling the caller stops the wait, not the erasure, so `cancelled` does not mean nothing was erased.
    public func forget() async throws -> Int {
        let id = UUID()
        try session.forget(id: id, at: .now)
        guard case .forgotten(let count) = try await reply(to: id) else { throw BridgeError.disconnected }
        return count
    }

    private func reply(to id: UUID) async throws -> Reply {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[id] = continuation
                pump()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        session.cancel(id)
        pump()
    }

    private func pump() {
        timer?.cancel()
        timer = nil
        let writable = link.map { $0.transport.bufferedBytes < limits.bufferedBytes } ?? false
        let output = session.poll(at: .now, writable: writable)
        // A refused send is treated as a lost frame. The session retries it until its deadline.
        for frame in output.frames { _ = link?.transport.send(frame) }
        for item in output.finished {
            waiters.removeValue(forKey: item.id)?.resume(with: item.result.mapError { $0 as any Error })
        }
        if session.status != published {
            published = session.status
            feed.send(published)
        }
        guard let wake = output.wake else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(until: wake, clock: .continuous) } catch { return }
            await self?.pump()
        }
    }
}
