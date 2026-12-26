import Foundation
import OrionBridge
import Synchronization
import WebRTC

/// Runs both bridges through the real DataChannelTransport.swift. No WebRTC library, network or app.
actor Store: EvidenceStore {
    private(set) var rows: [UUID] = []
    func record(_ observation: Observation, history: String) { rows.append(observation.id) }
    func answer(_ question: Question, history: String) throws -> Answer { try Answer(text: "\(rows.count)", finding: .unknown) }
    func forget(history: String) -> Int { defer { rows = [] }; return rows.count }
}

struct Failure: Error { let text: String }
func require(_ holds: Bool, _ text: String) throws { if !holds { throw Failure(text: text) } }
func until(_ text: String, _ limit: Double = 8, _ holds: () async -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(limit)
    while !(await holds()) {
        try require(ContinuousClock.now < end, "timed out: \(text)")
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// Two bridges and the two directions of one channel.
final class Session: Sendable {
    let toMac = RTCDataChannel(), toPhone = RTCDataChannel()
    let phoneLink: BridgeLink, macLink: BridgeLink
    let phone: PhoneBridge, mac: MacBridge
    let store: Store
    private let stalled = Mutex(false)
    private let pump = Mutex<Task<Void, Never>?>(nil)

    init(_ pair: UUID = UUID()) async {
        store = Store()
        phone = PhoneBridge(pairID: pair, labels: ["cup"])
        mac = MacBridge(pairID: pair, labels: ["cup"], store: store)
        phoneLink = BridgeLink(transport: DataChannelTransport(toMac))
        macLink = BridgeLink(transport: DataChannelTransport(toPhone))
        await mac.setAccepting([.observations, .questions])
        let (phone, mac, phoneLink, macLink) = (phone, mac, phoneLink, macLink)
        Task { await phone.run(on: phoneLink) }
        Task { await mac.run(on: macLink) }
        let task = Task { [weak self] in
            while !Task.isCancelled {
                self?.deliver()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        pump.withLock { $0 = task }
    }
    private func deliver() {
        guard !stalled.withLock({ $0 }) else { return }
        for buffer in toMac.drain() where buffer.isBinary { macLink.receive(buffer.data) }
        for buffer in toPhone.drain() where buffer.isBinary { phoneLink.receive(buffer.data) }
    }
    func stall(_ value: Bool) { stalled.withLock { $0 = value } }
    func share() async throws {
        try await until("ready") { await phone.status.phase == .ready }
        try require(try await phone.setSharing([.observations, .questions]).count == 2, "sharing")
    }
    static func frame() throws -> Observation {
        let cup = try ObservedObject(label: "cup", confidence: 0.9, box: NormalizedBox([0.1, 0.1, 0.4, 0.4]))
        return try Observation(id: UUID(), capturedAt: Date.now.timeIntervalSince1970, objects: Array(repeating: cup, count: 12))
    }
    func send() async throws {
        let frame = try Self.frame()
        try await phone.share(frame)
        try await until("receipt") { await phone.status.lastRecorded == frame.id }
    }
    func end() async {
        await phone.end()
        await mac.end()
        pump.withLock { $0?.cancel() }
    }
}

@main struct TransportCheck {
    static func contract() async throws {
        let channel = RTCDataChannel()
        let transport = DataChannelTransport(channel)
        let bytes = Data([79, 82, 66, 49, 0, 255])
        try require(transport.send(bytes), "an open channel refused")
        let sent = channel.drain()
        try require(sent.count == 1 && sent[0].data == bytes && sent[0].isBinary, "bytes changed or were not binary")
        for state in [RTCDataChannelState.connecting, .closing, .closed] {
            channel.contents.withLock { $0.state = state }
            let calls = channel.contents.withLock { $0.calls }
            try require(!transport.send(bytes), "\(state) accepted a packet")
            try require(channel.contents.withLock { $0.calls } == calls, "\(state) was asked to send")
        }
        channel.contents.withLock { $0.other = .max; $0.waiting = [] }
        try require(transport.bufferedBytes == .max, "a huge buffer was misreported")
        channel.contents.withLock { $0.state = .open; $0.other = 0; $0.refuses = true }
        try require(!transport.send(bytes), "a refusal was hidden")
    }

    /// The connection accepts bytes but moves none for five seconds, then recovers.
    static func stall() async throws {
        let session = await Session()
        try await session.share()
        session.stall(true)
        for step in 0..<100 {
            try? await session.phone.share(Session.frame())
            if step % 10 == 0 { let phone = session.phone; Task { _ = try? await phone.ask(Question(String(repeating: "Where ", count: 160))) } }
            try await Task.sleep(for: .milliseconds(50))
        }
        let (most, waiting) = session.toMac.contents.withLock { ($0.most, $0.waiting.count) }
        try require(most < 128 * 1024, "\(most) bytes were waiting")
        print("      stalled 5 s: at most \(most) bytes in \(waiting) packets waited in the channel")
        session.stall(false)
        try await session.send()
        let rows = await session.store.rows
        try require(Set(rows).count == rows.count, "a frame was stored twice")
        try require(try await session.phone.forget() == rows.count, "forget")
        try await Task.sleep(for: .milliseconds(300))
        try require(await session.store.rows.isEmpty, "a delayed packet came back after forget")
        await session.end()
    }

    /// Other traffic fills one direction. The bridge must add nothing, then continue.
    static func full(phoneSide: Bool) async throws {
        let session = await Session()
        try await session.share()
        let channel = phoneSide ? session.toMac : session.toPhone
        channel.contents.withLock { $0.other = 64 * 1024 }
        try await Task.sleep(for: .milliseconds(50))
        let before = channel.contents.withLock { $0.calls }
        let frame = try Session.frame()
        try await session.phone.share(frame)
        try await Task.sleep(for: .milliseconds(1200))
        try require(channel.contents.withLock { $0.calls } == before, "the bridge added to a full channel")
        try require(await session.phone.status.recorded == 0, "a frame was confirmed through a full channel")
        channel.contents.withLock { $0.other = 0 }
        try await until("receipt after the channel drained", 4) { await session.phone.status.lastRecorded == frame.id }
        try require(await session.store.rows == [frame.id], "not stored exactly once")
        await session.end()
    }

    /// WebRTC refuses packets for a while without closing.
    static func refused() async throws {
        let session = await Session()
        try await session.share()
        for channel in [session.toMac, session.toPhone] { channel.contents.withLock { $0.refuses = true } }
        let frame = try Session.frame()
        try await session.phone.share(frame)
        try await Task.sleep(for: .milliseconds(700))
        for channel in [session.toMac, session.toPhone] { channel.contents.withLock { $0.refuses = false } }
        try await until("receipt after a refusal", 4) { await session.phone.status.lastRecorded == frame.id }
        await session.end()
    }

    /// The channel starts closing before anyone calls `link.close()`. Nothing more may be handed to it.
    static func closing() async throws {
        let session = await Session()
        try await session.share()
        try await session.send()
        for channel in [session.toMac, session.toPhone] { channel.contents.withLock { $0.state = .closing } }
        let before = session.toMac.contents.withLock { $0.calls }
        try? await session.phone.share(Session.frame())
        let phone = session.phone
        let forget = Task { try await phone.forget() }
        try await Task.sleep(for: .milliseconds(700))
        try require(session.toMac.contents.withLock { $0.calls } == before, "a closing channel was used")
        await session.end()
        if case .success = await forget.result { throw Failure(text: "forget succeeded on a closing channel") }
        try require(await session.store.rows.count == 1, "a frame crossed a closing channel")
    }

    /// Ending both bridges releases the channels.
    static func released() async throws {
        weak var toMac: RTCDataChannel?
        weak var toPhone: RTCDataChannel?
        do {
            let session = await Session()
            (toMac, toPhone) = (session.toMac, session.toPhone)
            try await session.share()
            await session.end()
        }
        try await until("channels released") { toMac == nil && toPhone == nil }
    }

    static func main() async {
        let cases: [(String, @Sendable () async throws -> Void)] = [
            ("bytes, states and buffer size pass through", contract),
            ("a stalled connection stays small and recovers", stall),
            ("a full channel toward the Mac", { try await full(phoneSide: true) }),
            ("a full channel toward the phone", { try await full(phoneSide: false) }),
            ("WebRTC refuses packets for a while", refused),
            ("a closing channel gets nothing more", closing),
            ("both channels are released", released)
        ]
        let failed = await withTaskGroup(of: Bool.self) { group in
            for (name, run) in cases {
                group.addTask {
                    do { try await run(); print("pass  \(name)"); return false }
                    catch { print("FAIL  \(name): \((error as? Failure)?.text ?? "\(error)")"); return true }
                }
            }
            var count = 0
            for await failed in group where failed { count += 1 }
            return count
        }
        print("\(cases.count - failed) of \(cases.count) passed")
        exit(failed == 0 ? 0 : 1)
    }
}
