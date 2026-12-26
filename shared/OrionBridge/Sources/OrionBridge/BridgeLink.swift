import Foundation
import Synchronization

/// One open data channel. The app wraps its existing RTCDataChannel. See Integration/.
public protocol BridgeTransport: Sendable {
    /// Bytes the channel has accepted and not yet sent.
    var bufferedBytes: Int { get }
    /// Returns false when the channel is not open or cannot take the frame.
    func send(_ frame: Data) -> Bool
}

/// Carries one channel's incoming frames, in order, from any delegate thread to one session.
/// Create a new link for each channel. A link cannot be reused after it closes.
public final class BridgeLink: Sendable {
    let transport: any BridgeTransport
    private let frames: AsyncStream<Data>
    private let input: AsyncStream<Data>.Continuation
    private let claimed = Mutex(false)

    public init(transport: any BridgeTransport) {
        self.transport = transport
        // The peers retry, so a flood loses its oldest frames and memory stays bounded.
        (frames, input) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    /// Call this first and synchronously in the data channel delegate. True means the bridge owns
    /// the message and the app must not parse, display or log it.
    @discardableResult
    public func receive(_ data: Data) -> Bool {
        guard Frame.isBridge(data) else { return false }
        if data.count <= Frame.byteLimit { input.yield(data) }
        return true
    }

    /// Call when the channel leaves the open state. Safe to repeat.
    public func close() { input.finish() }

    /// A stream has one consumer. A second session must bring its own link.
    func claim() -> AsyncStream<Data>? {
        claimed.withLock { taken in
            defer { taken = true }
            return taken ? nil : frames
        }
    }
}

/// Monotonic time drives timeouts. Wall time is used only to check that a frame is live.
struct Moment: Sendable {
    var instant: ContinuousClock.Instant
    var wall: TimeInterval

    static var now: Moment { Moment(instant: .now, wall: Date.now.timeIntervalSince1970) }
}

/// Fixed limits for version 1. The Mac enforces its own copy of each one.
struct BridgeLimits: Sendable {
    var labels: Set<String>
    /// Oldest frame that still counts as live when the phone queues it.
    var liveWindow: TimeInterval = 10
    var handshake: Duration = .seconds(8)
    var reconnectGrace: Duration = .seconds(20)
    var observationDeadline: Duration = .seconds(4)
    var questionDeadline: Duration = .seconds(12)
    var controlDeadline: Duration = .seconds(8)
    var storeDeadline: Duration = .seconds(5)
    /// How often the phone repeats a choice that the Mac has not confirmed or not fully accepted.
    var consentCheck: Duration = .seconds(5)
    var firstRetry: Duration = .milliseconds(500)
    var maxRetry: Duration = .seconds(2)
    /// How long the Mac remembers a finished request. Longer than any phone deadline.
    var duplicateMemory: Duration = .seconds(30)
    var window = 4
    var observationsInFlight = 2
    var observationsQueued = 2
    var questionsPending = 4
    var macQueue = 8
    /// Finished requests the Mac remembers at once. Past this it answers busy until some expire.
    var remembered = 1024
    /// Ended sessions the Mac still refuses.
    var retiredSessions = 64
    var bufferedBytes = 64 * 1024

    init(labels: Set<String>) { self.labels = labels }
}
