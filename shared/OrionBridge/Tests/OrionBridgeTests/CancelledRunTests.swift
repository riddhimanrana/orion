import Foundation
import Testing
@testable import OrionBridge

/// An app can stop a bridge by cancelling the task that runs it and leave the channel open. The other side
/// gets no close event then, so it has to be told.
struct CancelledRunTests {
    private let store = PairedStore()
    private let phone = PhoneBridge(pairID: pairA, labels: labels)
    private let mac: MacBridge

    init() { mac = MacBridge(pairID: pairA, labels: labels, store: store) }

    private func connect() async throws -> (phone: Task<Void, Never>, mac: Task<Void, Never>, link: BridgeLink) {
        let (a, b, _) = Pipe.pair()
        let onPhone = Task { await phone.run(on: a) }
        let onMac = Task { await mac.run(on: b) }
        try await until { await phone.status.phase == .ready }
        try await until { await mac.status.phase == .ready }
        return (onPhone, onMac, b)
    }

    private func share() async throws {
        await mac.setAccepting([.observations, .questions])
        try await phone.setSharing([.observations, .questions])
        let frame = try observation(at: Date.now.timeIntervalSince1970)
        try await phone.share(frame)
        try await until { await phone.status.lastRecorded == frame.id }
    }

    @Test func `the Mac learns that the phone's task was cancelled, and a new channel resumes`() async throws {
        let first = try await connect()
        try await share()
        first.phone.cancel()
        try await until(.seconds(2)) { await mac.status.phase == .idle }
        #expect(await mac.status.offered.isEmpty)
        // Inside the grace period both owners' choices hold, as after any lost channel.
        first.mac.cancel()
        await first.mac.value
        _ = try await connect()
        #expect(await phone.status.active == [.observations, .questions])
        #expect(try await phone.ask(Question("Where is the cup?")).text == "1 frames")
    }

    @Test func `the phone learns that the Mac's task was cancelled and stops sharing`() async throws {
        let first = try await connect()
        try await share()
        first.mac.cancel()
        try await until(.seconds(2)) { await phone.status.phase == .refused(.endedByMac) }
        #expect(await phone.status.requested.isEmpty)
        await #expect(throws: BridgeError.notConnected) {
            try await phone.share(observation(at: Date.now.timeIntervalSince1970))
        }
        // The apps call this after the task returns. By then there is no session left to end.
        await mac.end()
        #expect(await store.frames.count == 1)
    }

    @Test func `a task cancelled before it starts does not leave the Mac waiting for a phone`() async throws {
        let (a, b, _) = Pipe.pair()
        let onMac = Task { await mac.run(on: b) }
        try await until { await mac.status.phase == .waiting }
        let onPhone = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await phone.run(on: a)
        }
        await onPhone.value
        try await until(.seconds(2)) { await mac.status.phase == .idle }
        onMac.cancel()
    }

    /// Closing a link reports a lost channel. The phone keeps its owner's choice for the next one.
    @Test func `a link that only closes says no goodbye`() async throws {
        let first = try await connect()
        try await share()
        first.link.close()
        await first.mac.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(await phone.status.requested == [.observations, .questions])
        _ = try await connect()
        try await until { await phone.status.active == [.observations, .questions] }
    }
}
