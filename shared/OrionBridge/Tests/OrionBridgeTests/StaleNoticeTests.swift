import Foundation
import Testing
@testable import OrionBridge

/// What the Mac accepts travels in a welcome, a notice and the reply to a choice, and none of them says when it was
/// written. The apps' channel keeps order. These tests do not, and pick when each message arrives.
struct StaleNoticeTests {
    private static let both: Set<SharingScope> = [.observations, .questions]

    /// Both sessions. Messages wait here until the test delivers them, and can be delivered again.
    private struct World {
        var phone = PhoneSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels), seed: 7)
        var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
        var toMac: [Data] = []
        var toPhone: [Data] = []
        var finished: [UUID: Result<Reply, BridgeError>] = [:]
        var time = 0
        private let start = ContinuousClock.now
        var now: Moment { Moment(instant: start + .milliseconds(time), wall: Simulation.wall + Double(time) / 1000) }

        mutating func poll() {
            let out = phone.poll(at: now, writable: true)
            toMac += out.frames
            for item in out.finished { finished[item.id] = item.result }
            toPhone += mac.poll(at: now).frames
        }
        /// Delivers everything in order until both sides are quiet.
        mutating func settle() {
            poll()
            while !toMac.isEmpty || !toPhone.isEmpty {
                let (up, down) = (toMac, toPhone)
                (toMac, toPhone) = ([], [])
                for data in up { mac.receive(data, at: now) }
                for data in down { phone.receive(data, at: now) }
                poll()
            }
        }
        mutating func askMac() { let up = toMac; toMac = []; for data in up { mac.receive(data, at: now) }; toPhone += mac.poll(at: now).frames }
        mutating func give(_ data: Data) { phone.receive(data, at: now); poll() }
        mutating func open(accepting: Set<SharingScope>) {
            mac.setAccepting(accepting)
            phone.attach(at: now)
            mac.attach(at: now)
            settle()
        }
    }

    @Test func `a delayed reply to a choice cannot undo a withdrawal`() throws {
        var world = World()
        world.open(accepting: Self.both)
        let choice = UUID()
        _ = try world.phone.setSharing(Self.both, id: choice, at: world.now)
        world.poll()
        world.askMac()
        let reply = try #require(world.toPhone.first)  // Says both, and is still on its way.
        world.toPhone = []
        world.mac.setAccepting([.questions])
        world.settle()
        #expect(world.finished[choice] == nil)
        world.give(reply)
        #expect(!world.phone.status.active.contains(.observations))
        #expect(world.finished[choice] == nil)  // The owner is not told a guess.
        world.settle()
        #expect(world.finished[choice] == .success(.sharing([.questions])))
        #expect(world.phone.status.active == [.questions])
        world.give(reply)
        world.settle()
        #expect(world.phone.status.active == [.questions])
    }

    /// The reply both ends the wait and withdraws questions, and one of those is ahead of it in line.
    @Test func `a reply that takes a scope away releases what waited for it`() throws {
        var world = World()
        world.open(accepting: Self.both)
        _ = try world.phone.setSharing([.questions], id: UUID(), at: world.now)
        world.settle()
        let (question, choice) = (UUID(), UUID())
        try world.phone.ask(Question("Where is the cup?"), id: question, at: world.now)
        _ = try world.phone.setSharing(Self.both, id: choice, at: world.now)
        world.poll()
        world.toMac.removeFirst()  // The question is lost.
        world.mac.setAccepting([.observations])
        world.toPhone = []
        world.askMac()
        world.give(try #require(world.toPhone.last))
        #expect(world.finished[question] == .failure(.notShared(.questions)))
        #expect(world.finished[choice] == .success(.sharing([.observations])))
        #expect(world.phone.status.active == [.observations] && world.phone.outstanding == 0)
    }

    @Test(arguments: [true, false]) func `a delayed welcome cannot undo a withdrawal`(restored: Bool) throws {
        var world = World()
        world.open(accepting: Self.both)
        _ = try world.phone.setSharing(Self.both, id: UUID(), at: world.now)
        world.settle()
        world.phone.detach(at: world.now)
        world.mac.detach(at: world.now)
        world.phone.attach(at: world.now)
        world.mac.attach(at: world.now)
        world.poll()
        world.askMac()
        let welcome = try #require(world.toPhone.first)
        world.toPhone = []
        world.mac.setAccepting([.questions])
        if restored { world.mac.setAccepting(Self.both) }
        world.poll()
        let notices = world.toPhone
        world.toPhone = []
        #expect(notices.count == (restored ? 2 : 1))
        for notice in notices { world.give(notice) }
        #expect(world.phone.status.phase == .connecting && world.phone.status.active.isEmpty)
        world.give(welcome)
        #expect(world.phone.status.phase == .ready && world.phone.status.active == [.questions])
        world.settle()  // No time passes, so the phone has to ask at once.
        #expect(world.phone.status.active == (restored ? Self.both : [.questions]))
    }

    /// The Mac's owner turns sharing on just as the phone's owner chooses. The notice was written before the Mac
    /// had the choice, so it says nothing is shared, but it arrives first. This needs no reordering.
    @Test func `a choice that crosses the Mac's own still succeeds`() throws {
        var world = World()
        world.open(accepting: [])
        world.mac.setAccepting(Self.both)
        world.toPhone += world.mac.poll(at: world.now).frames
        let choice = UUID()
        _ = try world.phone.setSharing(Self.both, id: choice, at: world.now)
        world.toMac += world.phone.poll(at: world.now, writable: true).frames
        world.settle()
        #expect(world.finished[choice] == .success(.sharing(Self.both)))
        #expect(world.phone.status.active == Self.both)
    }

    /// The caller knows the choice by its first ID, even after the phone has asked again under another.
    @Test func `a choice that was asked again can still be cancelled or replaced`() throws {
        for replacing in [true, false] {
            var world = World()
            world.open(accepting: [])
            world.mac.setAccepting(Self.both)
            world.toPhone += world.mac.poll(at: world.now).frames
            let choice = UUID()
            _ = try world.phone.setSharing(Self.both, id: choice, at: world.now)
            world.toMac += world.phone.poll(at: world.now, writable: true).frames
            let notice = world.toPhone.removeFirst()
            world.give(notice)
            world.askMac()
            world.give(world.toPhone.removeFirst())
            #expect(world.finished.isEmpty && world.phone.outstanding == 1)
            if replacing { _ = try world.phone.setSharing([.questions], id: UUID(), at: world.now) } else { world.phone.cancel(choice) }
            world.settle()
            #expect(world.finished[choice] == .failure(replacing ? .superseded : .cancelled))
            #expect(world.phone.status.active == (replacing ? [.questions] : Self.both))
        }
    }

    @Test func `turning sharing on at the Mac reaches the phone in one more round trip`() throws {
        var sim = Simulation()
        try sim.share()
        sim.mac.setAccepting([.questions])
        sim.run(50)
        #expect(sim.phone.status.active == [.questions])
        let asked = sim.sent("consent")
        sim.mac.setAccepting(Self.both)
        sim.run(50)
        #expect(sim.phone.status.active == Self.both)
        #expect(sim.sent("consent") == asked + 1)
        sim.run(20_000)
        #expect(sim.sent("consent") == asked + 1)
    }

    @Test func `a flood of old notices costs one question at a time`() throws {
        var sim = Simulation()
        try sim.share()
        let old = try Frame(session: Frame.decoded(sim.sent[0]).session, message: .scopes(Self.both)).encoded()
        sim.mac.setAccepting([.questions])
        sim.run(50)
        let asked = sim.sent("consent")
        for _ in 0..<200 {
            for _ in 0..<20 { sim.phone.receive(old, at: sim.now) }
            sim.run(5)
            #expect(sim.phone.status.active == [.questions])
            #expect(sim.phone.outstanding <= 1)
        }
        #expect(sim.sent("consent") - asked <= 101)  // One second of 10 ms round trips, for 4,000 notices.
        #expect(sim.jobs.isEmpty)
    }

    /// Every message is delayed by its own random time, and many arrive twice. Once a notice without a scope has
    /// arrived, only something the Mac wrote later may turn that scope on again.
    @Test(arguments: 1...60) func `no arrival order revives a withdrawn scope`(seed: Int) throws {
        var pick = SplitMix(state: UInt64(seed) &* 104_729)
        var world = World()
        world.open(accepting: Self.both)
        _ = try world.phone.setSharing(Self.both, id: UUID(), at: world.now)
        world.settle()
        let choices: [Set<SharingScope>] = [[], [.observations], [.questions], Self.both]
        var up: [(at: Int, data: Data)] = [], down: [(at: Int, written: Int, data: Data)] = []
        /// When the Mac last had each scope active, and the newest notice without it that the phone has read.
        var had: [SharingScope: Int] = [:], denied: [SharingScope: Int] = [:]
        var changes = 0
        for step in 0..<6000 {
            world.time += 5
            let calm = step >= 4000
            if !calm, Int.random(in: 0..<60, using: &pick) == 0 {
                world.mac.setAccepting(choices.randomElement(using: &pick)!)
                changes += 1
            }
            if !calm, Int.random(in: 0..<300, using: &pick) == 0, world.phone.status.phase == .ready {
                _ = try world.phone.setSharing(choices.randomElement(using: &pick)!, id: UUID(), at: world.now)
            }
            for packet in up where packet.at <= world.time { world.mac.receive(packet.data, at: world.now) }
            up.removeAll { $0.at <= world.time }
            for scope in world.mac.status.active { had[scope] = world.time }
            for packet in down.filter({ $0.at <= world.time }).shuffled(using: &pick) {
                if case .scopes(let scopes) = try Frame.decoded(packet.data).message {
                    for scope in SharingScope.allCases where !scopes.contains(scope) {
                        denied[scope] = max(denied[scope] ?? 0, packet.written)
                    }
                }
                world.phone.receive(packet.data, at: world.now)
                for scope in world.phone.status.active {
                    #expect(had[scope] ?? 0 >= denied[scope] ?? 0, "\(scope) came back at \(world.time) ms")
                }
            }
            down.removeAll { $0.at <= world.time }
            world.poll()
            for data in world.toMac { for _ in 0..<Int.random(in: 1...2, using: &pick) { up.append((world.time + Int.random(in: 5...(calm ? 20 : 900), using: &pick), data)) } }
            for data in world.toPhone { for _ in 0..<Int.random(in: 1...2, using: &pick) { down.append((world.time + Int.random(in: 5...(calm ? 20 : 900), using: &pick), world.time, data)) } }
            (world.toMac, world.toPhone) = ([], [])
        }
        #expect(changes > 20)
        #expect(world.phone.status.active == world.phone.status.requested.intersection(world.mac.status.accepting))
    }
}
