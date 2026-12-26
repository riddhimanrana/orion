import Foundation
import Synchronization
import Testing
@testable import OrionBridge

/// The Mac's channel. It can be full, or refuse a frame it seemed to have room for.
private final class Outgoing: BridgeTransport {
    enum State { case open, full, refusing }
    private let state = Mutex(State.open)
    private let peer: Mutex<Peer>
    private let kinds = Mutex<[String]>([])
    /// Withdrawal notices tried, delivered or refused.
    var notices: Int { kinds.withLock { $0.count } }

    init(to link: BridgeLink) { peer = Mutex(Peer(link: link)) }
    func become(_ value: State) { state.withLock { $0 = value } }
    var bufferedBytes: Int { state.withLock { $0 } == .full ? .max : 0 }
    func send(_ data: Data) -> Bool {
        if case .scopes? = (try? Frame.decoded(data))?.message { kinds.withLock { $0.append("scopes") } }
        guard state.withLock({ $0 }) == .open else { return false }
        return peer.withLock { $0.link?.receive(data) } ?? false
    }
}

/// Carries the phone's frames to the Mac once its link exists.
private final class Late: BridgeTransport {
    private let peer = Mutex(Peer())
    var bufferedBytes: Int { 0 }
    func connect(_ link: BridgeLink) { peer.withLock { $0.link = link } }
    func send(_ data: Data) -> Bool { peer.withLock { $0.link?.receive(data) } ?? false }
}

struct LostNoticeTests {
    /// The iPhone's cup check ends as soon as the Mac withdraws, but only if the phone hears about it.
    @Test(arguments: [true, false]) func `a withdrawal the channel could not take still reaches the phone`(full: Bool) async throws {
        let phone = PhoneBridge(pairID: pairA, labels: labels)
        let mac = MacBridge(pairID: pairA, labels: labels, store: FakeStore())
        let toMac = Late()
        let phoneLink = BridgeLink(transport: toMac)
        let toPhone = Outgoing(to: phoneLink)
        let macLink = BridgeLink(transport: toPhone)
        toMac.connect(macLink)
        await mac.setAccepting([.observations, .questions])
        Task { await phone.run(on: phoneLink) }
        Task { await mac.run(on: macLink) }
        try await until { await phone.status.phase == .ready }
        #expect(try await phone.setSharing([.observations, .questions]).count == 2)
        let before = toPhone.notices

        toPhone.become(full ? .full : .refusing)
        await mac.setAccepting([])
        try await Task.sleep(for: .milliseconds(100))
        #expect(await phone.status.active.count == 2)
        toPhone.become(.open)
        try await until(.seconds(3)) { await phone.status.active.isEmpty }
        #expect(await phone.status.phase == .ready)

        let after = toPhone.notices
        try await Task.sleep(for: .milliseconds(1200))
        #expect(toPhone.notices == after)  // Delivered once, then quiet.
        #expect(after - before <= 3)
    }

    /// Both owners change their minds while the channel refuses most of what the Mac sends. Once it recovers,
    /// both screens must show the same thing, and nothing the Mac had withdrawn may have been stored.
    @Test(arguments: 1...15) func `both sides agree once the channel recovers`(seed: Int) async throws {
        try await offPool {
            var sim = Simulation(seed: UInt64(seed))
            var pick = SplitMix(state: UInt64(seed) &* 7919)
            let choices: [Set<SharingScope>] = [[], [.observations], [.questions], [.observations, .questions]]
            try sim.share()
            for _ in 0..<40 {
                sim.refusal = [0, 0.7, 1].randomElement(using: &pick)!
                sim.writable = Int.random(in: 0..<4, using: &pick) > 0
                switch Int.random(in: 0..<3, using: &pick) {
                case 0: sim.mac.setAccepting(choices.randomElement(using: &pick)!)
                case 1: _ = try sim.phone.setSharing(choices.randomElement(using: &pick)!, id: UUID(), at: sim.now)
                default: if sim.phone.status.active.contains(.observations) { try sim.observe() }
                }
                let allowed = sim.mac.status.active.contains(.observations)
                let ran = sim.jobs.count
                sim.run(Int.random(in: 1...300, using: &pick) * 5)
                // A choice of the phone's own can still arrive and allow it, but the Mac's owner must have agreed.
                if !allowed, !sim.mac.status.accepting.contains(.observations) {
                    #expect(!sim.ran.dropFirst(ran + 1).contains { $0.scope == .observations })
                }
            }
            sim.refusal = 0
            sim.writable = true
            sim.run(1000)
            // From here the phone's own five second check has not had time to hide a lost notice.
            #expect(sim.mac.status.active.isSuperset(of: sim.phone.status.active))
            sim.run(12_000)
            #expect(sim.phone.status.active == sim.phone.status.requested.intersection(sim.mac.status.accepting))
            #expect(sim.mac.status.offered == sim.phone.status.requested)
        }
    }

    @Test func `a channel that stays full costs two tries a second and then one notice`() throws {
        var sim = Simulation()
        try sim.share()
        let before = sim.notices
        sim.refusal = 1
        sim.mac.setAccepting([.questions])
        sim.run(60_000)
        #expect((100...121).contains(sim.notices - before))
        #expect(sim.phone.status.active.count == 2)
        let tried = sim.notices
        sim.refusal = 0
        sim.run(600)
        #expect(sim.phone.status.active == [.questions])
        sim.run(60_000)
        #expect(sim.notices == tried + 1)
        // A lost notice belongs to its session. A new one starts from the greeting.
        sim.refusal = 1
        sim.mac.setAccepting([])
        sim.run(100)
        sim.drop()
        sim.refusal = 0
        #expect(sim.mac.missedNotice(at: sim.macNow) == nil)
        let ended = sim.notices
        sim.connect()
        sim.run(3000)
        #expect(sim.phone.status.phase == .ready && sim.phone.status.active.isEmpty && sim.notices == ended)
    }
}
