#if os(macOS)
import Foundation
import Synchronization
import Testing
import OrionBridge
@testable import OrionBridgeLoopback

private let labels: Set<String> = ["cup", "book", "bottle"]

/// Starts this checkout's memory-only server on a port chosen by the OS, with a temporary store.
private final class Server {
    static let root = URL(filePath: #filePath).appending(path: "../../../../..").standardizedFileURL
    static let python = root.appending(path: "research/.venv/bin/python")
    /// Off by default, so a plain `swift test` opens no socket.
    static let isEnabled = ProcessInfo.processInfo.environment["ORION_BRIDGE_REQUIRE_SERVER"] == "1"

    let port: UInt16
    private let process = Process()

    init(database: URL) async throws {
        process.executableURL = Self.python
        process.currentDirectoryURL = Self.root
        process.arguments = ["-m", "uvicorn", "main:app", "--app-dir", "server", "--host", "127.0.0.1",
                             "--port", "0", "--no-proxy-headers", "--no-use-colors"]
        process.environment = ["PATH": "/usr/bin:/bin", "ORION_MEMORY_ONLY": "1", "HF_HUB_OFFLINE": "1",
                               "ORION_MEMORY_PATH": database.path, "PYTHONDONTWRITEBYTECODE": "1"]
        let output = Pipe()
        process.standardError = output
        process.standardOutput = output
        let log = Mutex("")
        output.fileHandleForReading.readabilityHandler = { handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            log.withLock { $0 += text }
        }
        try process.run()
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            let text = log.withLock { $0 }
            if let match = text.firstMatch(of: #/running on http://127\.0\.0\.1:(\d+)/#), let port = UInt16(match.1) {
                self.port = port
                return
            }
            guard process.isRunning, ContinuousClock.now < deadline else {
                process.terminate()
                throw CocoaError(.executableLoad)
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
    }

    deinit { if process.isRunning { stop() } }
}

/// The bridge that runs a link keeps it. Two test channels that kept each other would never be released.
struct Peer { weak var link: BridgeLink? }

private final class Wire: BridgeTransport {
    private let peer = Mutex(Peer())
    private let seen = Mutex(Data())
    var bufferedBytes: Int { 0 }
    var traffic: String { seen.withLock { String(decoding: $0, as: UTF8.self) } }
    func connect(to link: BridgeLink) { peer.withLock { $0.link = link } }
    func send(_ frame: Data) -> Bool {
        seen.withLock { $0 += frame }
        return peer.withLock { $0.link?.receive(frame) } ?? false
    }
}

private struct Pair {
    let phone: PhoneBridge
    let mac: MacBridge
    let toMac = Wire()
    let toPhone = Wire()
    let phoneLink: BridgeLink
    let macLink: BridgeLink

    init(_ id: UUID, store: any EvidenceStore) async throws {
        phone = PhoneBridge(pairID: id, labels: labels)
        mac = MacBridge(pairID: id, labels: labels, store: store)
        phoneLink = BridgeLink(transport: toMac)
        macLink = BridgeLink(transport: toPhone)
        toMac.connect(to: macLink)
        toPhone.connect(to: phoneLink)
        Task { [phone, phoneLink] in await phone.run(on: phoneLink) }
        Task { [mac, macLink] in await mac.run(on: macLink) }
        await mac.setAccepting([.observations, .questions])
        try await until { await phone.status.phase == .ready }
        #expect(try await phone.setSharing([.observations, .questions]) == [.observations, .questions])
    }

    func see(_ objects: [ObservedObject]) async throws -> Observation {
        let frame = try Observation(id: UUID(), capturedAt: Date.now.timeIntervalSince1970, objects: objects)
        try await phone.share(frame)
        try await until { await phone.status.lastRecorded == frame.id }
        return frame
    }

    func ask(_ text: String) async throws -> Answer { try await phone.ask(Question(text)) }
}

private func until(_ condition: () async -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(12)
    while await !condition() {
        try #require(ContinuousClock.now < end, "Timed out waiting")
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func thing(_ label: String, _ x: Float) throws -> ObservedObject {
    try ObservedObject(label: label, confidence: 0.93, box: NormalizedBox([x, 0.36, x + 0.2, 0.68]))
}

/// Runs a server this process owns and closes the store for good before the server gives up its port.
/// The port is never named, reused or contacted again.
private func withOwnedServer(_ body: (LoopbackEvidenceStore) async throws -> Void) async throws {
    let folder = URL.temporaryDirectory.appending(path: "orion-bridge-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let server = try await Server(database: folder.appending(path: "fixture.sqlite"))
    defer { server.stop() }
    let store = try LoopbackEvidenceStore(port: server.port)
    do {
        try await body(store)
    } catch {
        await store.close()
        throw error
    }
    await store.close()
}

/// These open sockets on 127.0.0.1. Everything else in the package runs in memory.
@Suite(.enabled(if: Server.isEnabled, "Set ORION_BRIDGE_REQUIRE_SERVER=1 to start a local server"))
struct LoopbackTests {
    @Test func pairedChildRoundTrip() async throws {
        let id = UUID()
        let history = MacBridge.history(for: id)
        let service = try await PairedMemoryService.start(in: Server.root, for: id)
        do {
            let pair = try await Pair(id, store: service)
            let frame = try await pair.see([thing("cup", 0.7)])
            _ = try await pair.see([])
            let answer = try await pair.ask("Where is the cup now?")
            guard case .lastSeen(let sighting) = answer.finding else { throw BridgeFault.invalid }
            #expect(sighting.observationID == frame.id)
            #expect(sighting.box == frame.objects.first?.box)
            #expect(answer.text.contains("current location is unknown"))
            #expect(try await pair.ask("Where is my cup?").finding == .unsupported)
            await #expect(throws: BridgeFault.notPermitted) {
                _ = try await service.answer(Question("Where is the cup?"), history: MacBridge.history(for: UUID()))
            }
            #expect(try await pair.phone.forget() == 1)
            #expect(try await pair.ask("Where is the cup?").finding == .unknown)
            await pair.phone.end()
        } catch {
            await service.close()
            throw error
        }
        await service.close()
        await #expect(throws: PairedMemoryService.Failure.stopped) {
            _ = try await service.answer(Question("Where is the cup?"), history: history)
        }
    }


    @Test func `synthetic objects travel from the phone to the real server and back`() async throws {
        try await withOwnedServer(roundTrip)
    }

    private func roundTrip(_ store: LoopbackEvidenceStore) async throws {
        let first = try await Pair(UUID(), store: store)

        // Moved from left to right, then out of view.
        _ = try await first.see([thing("cup", 0.08), thing("book", 0.29)])
        let right = try await first.see([thing("cup", 0.73), thing("book", 0.29)])
        _ = try await first.see([])
        let answer = try await first.ask("Where is the cup now?")
        guard case .lastSeen(let evidence) = answer.finding else { Issue.record("No evidence: \(answer)"); return }
        #expect(evidence.observationID == right.id)
        #expect(evidence.seenAt == right.capturedAt)
        #expect(evidence.box == right.objects[0].box)
        #expect(evidence.confidence == right.objects[0].confidence)
        #expect(evidence.region == .right)
        #expect(evidence.near.isEmpty)
        #expect(answer.text.contains("current location is unknown"))

        #expect(try await first.ask("Where is the bottle?").finding == .unknown)
        #expect(try await first.ask("Why did the cup move?").finding == .unsupported)
        _ = try await first.see([thing("cup", 0.08), thing("cup", 0.73)])
        guard case .ambiguous(let choices) = try await first.ask("Where is the cup?").finding else {
            Issue.record("Two cups need a choice"); return
        }
        #expect(choices.map(\.region) == [.left, .right])

        // Another pair on the same server cannot read this history.
        let second = try await Pair(UUID(), store: store)
        #expect(try await second.ask("Where is the cup?").finding == .unknown)
        _ = try await second.see([thing("cup", 0.4)])

        // Erasure covers one pair only.
        #expect(try await first.phone.forget() > 0)
        #expect(try await first.ask("Where is the cup?").finding == .unknown)
        guard case .lastSeen = try await second.ask("Where is the cup?").finding else {
            Issue.record("Forget reached another pair"); return
        }

        // Only the contract's fields crossed the channel.
        let traffic = first.toMac.traffic + first.toPhone.traffic
        for word in ["image", "device", "token", "account", "current_location", "orion-pair-", "entity"] {
            #expect(!traffic.contains(word), "\(word) crossed the channel")
        }

        await first.phone.end()
        await second.phone.end()
    }

    @Test func `an idle socket still answers after twelve seconds`() async throws {
        try await withOwnedServer { store in
            #expect(try await store.answer(Question("Where is the cup?"), history: "idle").finding == .unknown)
            try await Task.sleep(for: .seconds(12))
            #expect(try await store.answer(Question("Where is the cup?"), history: "idle").finding == .unknown)
        }
    }
}
#endif
