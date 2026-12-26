import Foundation
import Synchronization
import Testing
@testable import OrionBridge

/// WebRTC calls its delegate on its own threads. This delivers each frame three times at once, from any thread
/// and in any order, and can play everything it carried again.
private final class ThreadedPipe: BridgeTransport {
    private static let threads = DispatchQueue(label: "delivery", attributes: .concurrent)
    private let peer = Mutex(Peer())
    private let carried = Mutex<[Data]>([])
    var bufferedBytes: Int { 0 }

    func send(_ frame: Data) -> Bool {
        carried.withLock { $0.append(frame) }
        deliver(frame)
        return true
    }
    private func deliver(_ frame: Data) {
        for _ in 0..<3 {
            Self.threads.async { [self] in
                usleep(.random(in: 0...2000))
                peer.withLock { $0.link }?.receive(frame)
            }
        }
    }
    func replay() { for frame in carried.withLock({ $0 }) { deliver(frame) } }

    static func pair() -> (phone: BridgeLink, mac: BridgeLink, pipes: [ThreadedPipe]) {
        let (a, b) = (ThreadedPipe(), ThreadedPipe())
        let (phone, mac) = (BridgeLink(transport: a), BridgeLink(transport: b))
        a.peer.withLock { $0.link = mac }
        b.peer.withLock { $0.link = phone }
        return (phone, mac, [a, b])
    }
}

private actor CountingStore: EvidenceStore {
    private(set) var recorded: [UUID] = []
    private(set) var kept: [UUID] = []
    private(set) var questions = 0
    func record(_ observation: Observation, history: String) { recorded.append(observation.id); kept.append(observation.id) }
    func answer(_ question: Question, history: String) throws -> Answer {
        questions += 1
        return try Answer(text: "\(kept.count) frames", finding: .unknown)
    }
    func forget(history: String) -> Int { defer { kept = [] }; return kept.count }
}

struct DeliveryTests {
    private static func open(_ phone: PhoneBridge, _ mac: MacBridge) async throws -> (BridgeLink, BridgeLink, [ThreadedPipe]) {
        let link = ThreadedPipe.pair()
        Task { await phone.run(on: link.phone) }
        Task { await mac.run(on: link.mac) }
        try await until { await phone.status.phase == .ready }
        return link
    }
    private static func send(_ phone: PhoneBridge) async throws -> UUID {
        let frame = try observation(at: Date.now.timeIntervalSince1970)
        try await phone.share(frame)
        try await until { await phone.status.lastRecorded == frame.id }
        return frame.id
    }

    @Test(.timeLimit(.minutes(1)), arguments: 1...6)
    func `copies arriving together on many threads run once and never return after forget`(run: Int) async throws {
        let store = CountingStore()
        let phone = PhoneBridge(pairID: pairA, labels: labels)
        let mac = MacBridge(pairID: pairA, labels: labels, store: store)
        await mac.setAccepting([.observations, .questions])
        var pipes: [ThreadedPipe] = []
        var sent: [UUID] = []
        for connection in 1...3 {
            let (a, b, new) = try await Self.open(phone, mac)
            pipes += new
            #expect(try await phone.setSharing([.observations, .questions]) == [.observations, .questions])
            for _ in 0..<5 { sent.append(try await Self.send(phone)) }
            #expect(try await phone.ask(Question("Where is the cup?")).text == "5 frames")
            #expect(try await phone.forget() == 5)
            for pipe in pipes { pipe.replay() }
            // The channel closes while copies are still arriving, and both sides report it at once.
            await withTaskGroup { group in
                for link in [a, b, a, b] { group.addTask { link.close() } }
            }
            try await until { await phone.status.phase == .reconnecting }
            #expect(await store.recorded == sent)
            #expect(await store.kept.isEmpty)
            #expect(await store.questions == connection)
        }
    }

    @Test func `a late copy of a question does not run again after forget`() throws {
        var sim = Simulation()
        try sim.share()
        try sim.observe()
        try sim.ask()
        sim.run(100)
        let question = try #require(sim.sent.last { data in
            if case .request(let request)? = try? Frame.decoded(data).message { request.body.scope == .questions } else { false }
        })
        _ = try sim.phone.forget(id: UUID(), at: sim.now)
        sim.mac.receive(question, at: sim.macNow)  // Before the Mac hears of the forget, it is still a repeat.
        sim.run(100)
        #expect(sim.jobs.count == 3)
        sim.mac.receive(question, at: sim.macNow)
        sim.run(100)
        #expect(sim.jobs.count == 3)
        try sim.ask()
        sim.run(100)
        #expect(sim.jobs.count == 4)
    }

    // MARK: Damaged packets

    /// Changes one packet the way a broken or hostile peer could. Many results are still valid JSON.
    private static func damage(_ data: Data, with others: [Data], _ random: inout SplitMix) -> Data {
        var data = data
        switch Int.random(in: 0..<6, using: &random) {
        case 0: data[data.indices.randomElement(using: &random)!] = .random(in: 0...255, using: &random)
        case 1: data.removeSubrange(data.indices.randomElement(using: &random)!...)
        case 2: data = data.prefix(data.count / 2) + others.randomElement(using: &random)!.suffix(data.count / 2)
        default:
            // Replace one value, or take the same field from another packet.
            guard var text = String(data: data.dropFirst(4), encoding: .utf8) else { return data }
            let values = text.matches(of: #/:(-?[0-9][0-9.eE+-]*|"[^"]*"|\[[^\[\]]*\])/#)
            guard let value = values.randomElement(using: &random) else { return data }
            let donor = String(decoding: others.randomElement(using: &random)!.dropFirst(4), as: UTF8.self)
            let extremes = ["-1", "0", "9223372036854775807", "-9223372036854775808", "1e300", "1e999", "null", "\"\"", "[]",
                            "[\"observations\",\"questions\"]", "\"forget\"", "\"observe\"", "\"bye\"", "\"hello\"",
                            donor.matches(of: #/:("[^"]*"|\[[^\[\]]*\])/#).randomElement(using: &random).map { String($0.output.1) } ?? "1"]
            text.replaceSubrange(value.output.1.startIndex..<value.output.1.endIndex, with: extremes.randomElement(using: &random)!)
            data = Frame.magic + Data(text.utf8)
        }
        return data
    }

    private struct Broken: Error { let reason: String; let seed: UInt64 }
    /// Throws, because an expectation on a simulation thread is not reported against its test case.
    private static func require(_ holds: Bool, _ reason: String, _ seed: UInt64) throws {
        if !holds { throw Broken(reason: reason, seed: seed) }
    }

    @Test(arguments: 1...20) func `damaged packets never make the phone share or stop the next connection from working`(seed: Int) async throws {
        try await offPool {
            for part in 0..<10 { try Self.checkDamage(UInt64(seed * 1000 + part)) }
        }
    }

    static func checkDamage(_ seed: UInt64) throws {
        var random = SplitMix(state: seed)
        // Real packets from this pair in both directions, for material.
        var source = Simulation(seed: seed)
        try source.share()
        try source.observe(); try source.ask()
        source.run(100)
        _ = try source.phone.forget(id: UUID(), at: source.now)
        source.run(100)

        var sim = Simulation(seed: seed)
        sim.mac.setAccepting([.observations, .questions])
        sim.connect()
        sim.run(50)
        let shares = Bool.random(using: &random)  // Half the runs never turn sharing on.
        if shares { _ = try sim.phone.setSharing([.observations, .questions], id: UUID(), at: sim.now) }
        var asked = Set<UUID>()
        for step in 0..<60 {
            // The app tries every time. Without the owner's choice each call must be refused.
            if let id = try? sim.observe() { asked.insert(id) }
            if let id = try? sim.ask() { asked.insert(id) }
            // Each change makes the Mac announce its scopes, which gives the damage more to work with.
            sim.mac.setAccepting(step % 4 == 3 ? [] : [.observations, .questions])
            sim.run(5)
            let material = source.sent + sim.sent + source.replies + sim.replies
            for _ in 0..<4 {
                let packet = damage((sim.sent + sim.replies).randomElement(using: &random)!, with: material, &random)
                let toMac = Bool.random(using: &random)
                let before = (sim.mac.status, sim.mac.outstanding, sim.phone.status, sim.phone.outstanding)
                if toMac { sim.mac.receive(packet, at: sim.macNow) } else { sim.phone.receive(packet, at: sim.now) }
                if (try? Frame.decoded(packet)) == nil {
                    try require(before == (sim.mac.status, sim.mac.outstanding, sim.phone.status, sim.phone.outstanding),
                            "an unreadable packet had an effect", seed)
                }
            }
            sim.run(5)
            try require(sim.mac.outstanding <= 9 && sim.phone.outstanding <= 12, "a side holds too many requests", seed)
        }
        // The phone sends evidence only if its owner turned sharing on, whatever the Mac says.
        let evidence = sim.sent.compactMap { try? Frame.decoded($0) }.compactMap { frame -> UUID? in
            if case .request(let request) = frame.message, request.body.scope != nil { request.id } else { nil }
        }
        try require(shares || evidence.isEmpty, "the phone sent evidence its owner did not share", seed)
        try require(shares || asked.isEmpty, "the app could share without its owner", seed)
        try require(asked.isSuperset(of: evidence), "the phone sent evidence the app did not", seed)
        try require(sim.results.values.allSatisfy { $0.count == 1 }, "a request finished twice", seed)

        // Both sides still work on the next channel.
        sim.drop()
        sim.run(100)
        sim.mac.setAccepting([])
        try sim.share()
        try require(sim.phone.status.active == [.observations, .questions], "sharing did not resume on the next channel", seed)
        sim.run(50)
        let id = try sim.observe()
        sim.run(1500)
        try require(sim.phone.status.lastRecorded == id, "the next frame was refused", seed)
    }
}
