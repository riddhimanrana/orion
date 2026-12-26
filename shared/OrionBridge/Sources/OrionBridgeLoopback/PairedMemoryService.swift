#if os(macOS)
import Foundation
import OrionBridge
import Synchronization

/// One temporary Python service for one approved Mac bridge. Closing its input ends the service.
/// Keep it through a transport reconnect. Close it when the Mac ends the pair.
public actor PairedMemoryService: EvidenceStore {
    public enum Failure: Error { case missingRuntime, startup, stopped }

    private struct Ready: Decodable {
        let port: UInt16
        let instance_id: UUID
    }

    private let child: Process
    private let input: FileHandle
    private let history: String
    private let grant: UUID
    private let ready: Ready
    private var store: LoopbackEvidenceStore
    private var stopped = false

    private init(_ child: Process, input: FileHandle, history: String, grant: UUID, ready: Ready) throws {
        self.child = child
        self.input = input
        self.history = history
        self.grant = grant
        self.ready = ready
        store = try LoopbackEvidenceStore(port: ready.port, instance: ready.instance_id, grant: grant)
    }

    /// The trusted checkout and authenticated pair come from the Mac app. The child chooses the port.
    public static func start(in checkout: URL, for pairID: UUID) async throws -> PairedMemoryService {
        let python = checkout.appending(path: "research/.venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: checkout.appending(path: "server/paired_main.py").path)
        else { throw Failure.missingRuntime }
        let history = MacBridge.history(for: pairID)
        let grant = UUID()
        let bootstrap = try JSONEncoder().encode(["history": history, "grant": grant.uuidString.lowercased()])
        let child = Process()
        child.currentDirectoryURL = checkout
        child.executableURL = python
        child.arguments = ["-B", "-m", "server.paired_main"]
        child.environment = ["PATH": "/usr/bin:/bin", "HF_HUB_OFFLINE": "1", "PYTHONNOUSERSITE": "1"]
        let input = Pipe()
        let output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let receipt = Mutex(Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            receipt.withLock { bytes in
                if bytes.count <= 256 { bytes.append(data.prefix(257)) }
            }
        }
        defer { output.fileHandleForReading.readabilityHandler = nil }
        try Task.checkCancellation()
        try child.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: bootstrap + Data([10]))
            let deadline = ContinuousClock.now + .seconds(12)
            while child.isRunning, ContinuousClock.now < deadline {
                try Task.checkCancellation()
                let data = receipt.withLock { $0 }
                guard data.count <= 256 else { throw Failure.startup }
                if data.last == 10 {
                    let ready = try JSONDecoder().decode(Ready.self, from: data)
                    return try PairedMemoryService(child, input: input.fileHandleForWriting, history: history,
                                                   grant: grant, ready: ready)
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw Failure.startup
        } catch {
            try? input.fileHandleForWriting.close()
            if child.isRunning { child.terminate() }
            throw error
        }
    }

    private func connection(for requested: String) async throws -> LoopbackEvidenceStore {
        guard requested == history else { throw BridgeFault.notPermitted }
        let previous = store
        let closed = await previous.isClosed
        guard !stopped, child.isRunning else { throw Failure.stopped }
        if closed && previous === store {
            store = try LoopbackEvidenceStore(port: ready.port, instance: ready.instance_id, grant: grant)
        }
        return store
    }

    public func record(_ observation: Observation, history: String) async throws {
        try await connection(for: history).record(observation, history: history)
    }

    public func answer(_ question: Question, history: String) async throws -> Answer {
        try await connection(for: history).answer(question, history: history)
    }

    public func forget(history: String) async throws -> Int { throw BridgeFault.invalid }

    public func forget(_ erasure: Erasure, history: String) async throws -> Int {
        try await connection(for: history).forget(erasure, history: history)
    }

    public func close() async {
        guard !stopped else { return }
        stopped = true
        await store.close()
        try? input.close()
        let deadline = ContinuousClock.now + .seconds(4)
        while child.isRunning && ContinuousClock.now < deadline && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
        if child.isRunning { child.terminate() }
    }

    deinit { try? input.close() }
}
#endif
