import Foundation
import Testing
@testable import OrionBridge

/// A link keeps its transport, as it should. A pair of test channels must not also keep each other, or each
/// replaced connection would stay in memory and hide a leak in the bridge.
struct PeerLifetimeTests {
    private struct Watch {
        weak var phone: BridgeLink?
        weak var mac: BridgeLink?
        weak var pipe: Pipe?
        var gone: Bool { phone == nil && mac == nil && pipe == nil }
    }

    /// Opens one connection that only the two bridges keep.
    private func connect(_ phone: PhoneBridge, _ mac: MacBridge) async throws -> Watch {
        let (a, b, pipe) = Pipe.pair()
        Task { await phone.run(on: a) }
        Task { await mac.run(on: b) }
        try await until { await phone.status.phase == .ready }
        return Watch(phone: a, mac: b, pipe: pipe)
    }

    @Test func `an unused pair is released`() {
        var watch = Watch()
        do {
            let (a, b, pipe) = Pipe.pair()
            watch = Watch(phone: a, mac: b, pipe: pipe)
            #expect(!watch.gone)
        }
        #expect(watch.gone)
    }

    @Test func `the bridges keep their open channel and release a replaced or ended one`() async throws {
        let phone = PhoneBridge(pairID: pairA, labels: labels)
        let mac = MacBridge(pairID: pairA, labels: labels, store: FakeStore())
        await mac.setAccepting([.observations, .questions])
        let first = try await connect(phone, mac)
        #expect(try await phone.setSharing([.observations, .questions]).count == 2)
        #expect(first.phone != nil && first.mac != nil && first.pipe != nil)

        let second = try await connect(phone, mac)
        try await until { first.gone }
        // The phone still said ready from the first connection when `connect` looked.
        try await until { await phone.status.phase == .ready }
        #expect(second.phone != nil && second.mac != nil && second.pipe != nil)
        #expect(try await phone.ask(Question("Where is the cup?")).text == "0 frames")

        await phone.end()
        await mac.end()
        try await until { second.gone }
    }
}
