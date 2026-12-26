import Foundation

/// Where the Mac keeps shared evidence. Each call must be safe to repeat with the same input.
public protocol EvidenceStore: Sendable {
    /// `history` is an opaque name for one pair. Never mix two histories.
    func record(_ observation: Observation, history: String) async throws
    func answer(_ question: Question, history: String) async throws -> Answer
    func forget(history: String) async throws -> Int
    /// Erases the whole history. A store that keeps `erasure` can survive a retry and a restart.
    /// Without this method the bridge calls `forget(history:)`.
    func forget(_ erasure: Erasure, history: String) async throws -> Int
}

extension EvidenceStore {
    public func forget(_ erasure: Erasure, history: String) async throws -> Int {
        try await forget(history: history)
    }
}

/// One forget from the phone.
public struct Erasure: Equatable, Sendable {
    /// Every retry of one forget has the same ID. A store that already ran it must return the first
    /// count and erase nothing, because newer frames may be stored by then.
    public let id: UUID
    /// When the phone asked, in Unix seconds on the phone's clock. Afterwards refuse any frame captured
    /// at or before this by throwing `BridgeFault.stale`. Do not use it to choose what to erase, because
    /// a phone clock that moved back would leave frames behind.
    public let cutoff: TimeInterval

    public init(id: UUID, cutoff: TimeInterval) {
        self.id = id
        self.cutoff = cutoff
    }
}

/// The Mac's side of one paired session. Create one per active pair and keep it across reconnects.
///
/// It accepts nothing until `setAccepting` is called, even from a phone that wants to share.
public actor MacBridge {
    /// A new stream for each observer, starting with the latest state. A slow reader sees only the newest.
    public nonisolated var statusUpdates: AsyncStream<MacBridgeStatus> { feed.stream() }
    public var status: MacBridgeStatus { session.status }

    private nonisolated let feed = StatusFeed<MacBridgeStatus>()
    private let limits: BridgeLimits
    private let history: String
    private var store: any EvidenceStore
    private var session: MacSession
    private var published = MacBridgeStatus()
    private var link: BridgeLink?
    private var timer: Task<Void, Never>?
    private var job: Task<Void, Never>?

    /// - Parameters:
    ///   - pairID: the pair ID in the Mac's own signaling token, never one the phone sends.
    ///   - labels: the same vocabulary the phone uses.
    public init(pairID: UUID, labels: Set<String>, store: any EvidenceStore) {
        self.init(pairID: pairID, limits: BridgeLimits(labels: labels), store: store)
    }

    init(pairID: UUID, limits: BridgeLimits, store: any EvidenceStore) {
        let pair = PairIdentity(pairID)
        self.limits = limits
        self.store = store
        history = pair.history
        session = MacSession(pair: pair, limits: limits)
    }

    deinit {
        timer?.cancel()
        job?.cancel()
        feed.finish()
    }

    /// The opaque name this pair's evidence is stored under. The Mac's launcher gives it to the server it
    /// starts. It names a history and proves nothing about who is asking.
    public static func history(for pairID: UUID) -> String { PairIdentity(pairID).history }

    /// Serves one open channel until it closes. Call again with a new link after a reconnect.
    /// Cancelling the task also stops it and tells the phone, which then turns sharing off.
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
        // A cancelled task can leave its channel open, so the phone would never hear that this side left.
        session.detach(at: .now, sayingGoodbye: Task.isCancelled)
        pump()
        self.link = nil
    }

    /// The Mac owner's choice. Removing a scope refuses queued work. A job already running may finish.
    /// The choice ends 20 seconds after a lost session unless the paired phone returns first.
    public func setAccepting(_ scopes: Set<SharingScope>) {
        pump()  // Expire an old choice first, so a late timer cannot remove this one.
        session.setAccepting(scopes)
        pump()
    }

    /// Swaps in a new store after the old one closed. Unlike a new bridge, this keeps the forget cutoff.
    /// A call still running on the old store is cancelled and its result is ignored, even if it succeeds.
    /// Nothing starts on the new store until that call returns. The phone retries a frame or question.
    /// A forget runs again by itself, before anything newer.
    /// Call only after the owner restarts or confirms the server.
    public func replaceStore(with store: any EvidenceStore) {
        self.store = store
        session.replaceStore()
        pump()
    }

    /// Withdraws acceptance and tells the phone. Call on Disconnect and when the pair changes.
    public func end() {
        session.end(at: .now)
        pump()
        link?.close()
        link = nil
    }

    private func pump() {
        timer?.cancel()
        timer = nil
        let output = session.poll(at: .now)
        if output.cancelRunning { job?.cancel() }
        var missed = false
        for frame in output.frames {
            // The phone retries, so dropping a reply is safe and keeps a slow channel bounded.
            guard let transport = link?.transport, transport.bufferedBytes < limits.bufferedBytes,
                  transport.send(frame) else { missed = true; continue }
        }
        // The phone did not ask for a notice, so it would never know to retry one.
        let noticeDue = missed && output.notice ? session.missedNotice(at: .now) : nil
        if let next = output.start {
            let (store, history) = (store, history)
            job = Task { [weak self] in
                let result = await Self.perform(next.request, in: store, history: history)
                await self?.finish(next, result)
            }
        }
        if session.status != published {
            published = session.status
            feed.send(published)
        }
        guard let wake = [output.wake, noticeDue].compactMap(\.self).min() else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(until: wake, clock: .continuous) } catch { return }
            await self?.pump()
        }
    }

    private func finish(_ job: MacSession.Job, _ result: Result<Reply, BridgeFault>) {
        session.finish(job, result, at: .now)
        pump()
    }

    /// Store errors become a code. Their text can hold local paths or evidence, so it stays here.
    private static func perform(_ request: Request, in store: any EvidenceStore,
                                history: String) async -> Result<Reply, BridgeFault> {
        do {
            switch request.body {
            case .observe(let observation):
                try await store.record(observation, history: history)
                return .success(.recorded)
            case .ask(let question):
                return .success(.answer(try await store.answer(question, history: history)))
            case .forget:
                return .success(.forgotten(try await store.forget(
                    Erasure(id: request.id, cutoff: request.sentAt), history: history)))
            case .consent:
                return .failure(.invalid)
            }
        } catch let fault as BridgeFault {
            return .failure(fault)
        } catch {
            return .failure(.unavailable)
        }
    }
}
