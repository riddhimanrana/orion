import Foundation
import Synchronization

/// The few names DataChannelTransport.swift uses, in memory. It holds bytes until the test drains them, which
/// is how a slow connection looks to the app. Never add this to an app: it takes the real module's name.
public enum RTCDataChannelState: Sendable { case connecting, open, closing, closed }

public final class RTCDataBuffer: Sendable {
    public let data: Data
    public let isBinary: Bool
    public init(data: Data, isBinary: Bool) { (self.data, self.isBinary) = (data, isBinary) }
}

public final class RTCDataChannel: Sendable {
    public struct Contents: Sendable {
        public var state = RTCDataChannelState.open
        public var waiting: [RTCDataBuffer] = []
        /// Bytes from other traffic on the same channel.
        public var other: UInt64 = 0
        public var refuses = false
        /// Every call to `sendData`, accepted or not.
        public var calls = 0
        public var most: UInt64 = 0
        var amount: UInt64 { waiting.reduce(other) { $0 + UInt64($1.data.count) } }
    }
    public let contents = Mutex(Contents())
    public init() {}
    public var readyState: RTCDataChannelState { contents.withLock { $0.state } }
    public var bufferedAmount: UInt64 { contents.withLock { $0.amount } }
    public func sendData(_ buffer: RTCDataBuffer) -> Bool {
        contents.withLock {
            $0.calls += 1
            guard $0.state == .open, !$0.refuses else { return false }
            $0.waiting.append(buffer)
            $0.most = max($0.most, $0.amount)
            return true
        }
    }
    public func drain() -> [RTCDataBuffer] {
        contents.withLock { defer { $0.waiting = [] }; return $0.waiting }
    }
}
