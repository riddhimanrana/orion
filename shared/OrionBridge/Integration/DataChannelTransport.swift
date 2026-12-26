import Foundation
import OrionBridge
import WebRTC

/// Add this file to both app targets. It is outside the package so the package needs no WebRTC binary.
/// RTCDataChannel moves its own calls to WebRTC's threads, which makes it safe to share here.
nonisolated final class DataChannelTransport: BridgeTransport, @unchecked Sendable {
    private let channel: RTCDataChannel

    init(_ channel: RTCDataChannel) { self.channel = channel }

    var bufferedBytes: Int { Int(clamping: channel.bufferedAmount) }

    func send(_ frame: Data) -> Bool {
        channel.readyState == .open && channel.sendData(RTCDataBuffer(data: frame, isBinary: true))
    }
}
