#if os(macOS)
import Foundation
import OrionBridge

/// Sends shared evidence to Orion's memory-only Python server on this Mac.
///
/// The address is always 127.0.0.1. The caller chooses only the port, and the server must report the
/// model-free split profile before any evidence is sent. This type never listens for connections.
///
/// One store uses one connection. If it is lost, another program or another Orion server may own the
/// port, so the store closes for good and never dials again. A forget answered by a different server
/// would report success and erase nothing. Create a new store once you know which server is running.
///
/// `init(port:instance:grant:)` uses the server's paired contract, described in handoffs/store.md. It can refuse an
/// erased frame after a Mac app restart and recognize a retried forget. `init(port:)` uses the older messages.
public actor LoopbackEvidenceStore: EvidenceStore {
    public enum Failure: Error, Equatable {
        case invalidPort
        /// The grant must be its own random value, not the instance ID that the server announces.
        case invalidGrant
        /// Something else is on the port, or Orion is running with models or cloud services.
        case wrongProfile
        /// The server is not the expected instance or does not offer the paired contract. Nothing was sent.
        case wrongInstance
        case unexpectedReply
        case busy
        /// The connection was lost or closed. Create a new store.
        case closed
    }

    private let port: UInt16
    private let deadline: Duration
    /// Set for the paired contract. There is no way back to the older messages.
    private let instance: UUID?
    /// The one history this paired connection serves.
    private var history: String?
    private let connect: @Sendable (UInt16) -> any LoopbackSocket
    private var connection: (any LoopbackSocket)?
    private var busy = false
    public private(set) var isClosed = false

    public init(port: UInt16) throws {
        try self.init(port: port, deadline: .seconds(4)) { LoopbackConnection(port: $0) }
    }

    /// Uses the paired contract with one server that the Mac app started.
    ///
    /// No evidence, question or forget is sent unless both the server's status and its connection
    /// acknowledgement name this instance. The grant travels only in the `Authorization` header of those two
    /// requests. It reaches whatever owns the port before the instance is checked, so the launcher must learn
    /// the port from its own child process and make a new grant each time it starts one.
    ///
    /// - Parameters:
    ///   - instance: the ID the launched process reported to its launcher. Never copy it from `/status`, where
    ///     any program that owns the port could name itself. A restarted server has a new ID and no evidence,
    ///     so it needs a new store and the owner's approval.
    ///   - grant: a fresh random ID that only the launcher and its child know. Never log or save it.
    public init(port: UInt16, instance: UUID, grant: UUID) throws {
        guard grant != instance else { throw Failure.invalidGrant }
        try self.init(port: port, instance: instance, deadline: .seconds(4)) { LoopbackConnection(port: $0, grant: grant) }
    }

    /// The deadline covers connecting and must stay below the bridge's five-second job limit.
    /// Tests pass their own `connect`, so they need no port or server.
    init(port: UInt16, instance: UUID? = nil, deadline: Duration,
         connect: @escaping @Sendable (UInt16) -> any LoopbackSocket) throws {
        guard port >= 1024 else { throw Failure.invalidPort }
        self.port = port
        self.instance = instance
        self.deadline = deadline
        self.connect = connect
    }

    deinit { connection?.cancel() }

    /// Closes the socket for good. Every later call throws `Failure.closed`.
    public func close() {
        isClosed = true
        connection?.cancel()
        connection = nil
    }

    public func record(_ observation: Observation, history: String) async throws {
        let detections = observation.objects.map {
            Detection(label: $0.label, confidence: $0.confidence, bbox: $0.box.values)
        }
        if let instance {
            var packet = PairedPacket("paired_record", instance, history, observation.id)
            packet.timestamp = observation.capturedAt
            packet.detections = detections
            _ = try await exchange(packet, reply: "paired_recorded", as: Envelope.self)
            return
        }
        let id = observation.id.uuidString
        let packet = FramePacket(frame_id: id, timestamp: observation.capturedAt, device_id: history,
                                 detections: detections)
        try await exchange { connection, _ in
            try await connection.send(packet)
            let update = try await connection.receive(FrameUpdate.self, type: "live_update")
            let done = try await connection.receive(FrameDone.self, type: "frame_processed")
            guard update.frame_id == id, update.error == nil, done.frame_id == id else {
                throw Failure.unexpectedReply
            }
        }
    }

    public func answer(_ question: Question, history: String) async throws -> Answer {
        if let instance {
            var packet = PairedPacket("paired_answer", instance, history, UUID())
            packet.question = question.text
            return try await exchange(packet, reply: "paired_answered", as: Recall.self).checked()
        }
        let id = UUID().uuidString
        let packet = PromptPacket(prompt_id: id, question: question.text,
                                  timestamp: Date.now.timeIntervalSince1970, device_id: history)
        let reply = try await exchange { connection, _ in
            try await connection.send(packet)
            let reply = try await connection.receive(PromptReply.self, type: "user_prompt_response")
            guard reply.response_id == id else { throw Failure.unexpectedReply }
            return reply
        }
        guard reply.error == nil else { throw Failure.unexpectedReply }
        return try reply.recall.checked()
    }

    public func forget(_ erasure: Erasure, history: String) async throws -> Int {
        guard let instance else { return try await forget(history: history) }
        var packet = PairedPacket("paired_forget", instance, history, erasure.id)
        packet.cutoff = erasure.cutoff
        return try await exchange(packet, reply: "paired_forgotten", as: Forgotten.self).deleted
    }

    /// The paired contract needs the phone's request, so a paired store refuses this call.
    public func forget(history: String) async throws -> Int {
        guard instance == nil else { throw BridgeFault.invalid }
        return try await exchange { connection, _ in
            try await connection.send(ForgetPacket(device_id: history))
            return try await connection.receive(Forgotten.self, type: "memory_forgotten").deleted
        }
    }

    /// Part of the deadline kept for the reply. Without it the server could commit in time and still be
    /// reported as failed.
    private static let replyMargin: Duration = .milliseconds(200)

    /// One paired request and its one reply.
    private func exchange<T: Decodable & Sendable>(_ packet: PairedPacket, reply: String, as kind: T.Type) async throws -> T {
        guard history == nil || history == packet.device_id else { throw BridgeFault.invalid }
        history = packet.device_id
        return try await exchange { connection, expires in
            var packet = packet
            let left = (ContinuousClock.now.duration(to: expires) - Self.replyMargin) / .milliseconds(1)
            packet.budget_ms = min(Int(left), 4000)
            guard packet.budget_ms >= 1 else { throw BridgeFault.unavailable }  // Nothing was sent.
            try await connection.send(packet)
            let data = try await connection.read()
            let head = try JSONDecoder().decode(PairedReply.self, from: data)
            guard head.request_id == packet.id else { throw Failure.unexpectedReply }
            if head.type == "paired_error" {
                switch head.code {
                case "stale": throw BridgeFault.stale
                case "invalid": throw BridgeFault.invalid
                case "conflict": throw BridgeFault.conflict
                case "expired", "unavailable": throw BridgeFault.unavailable
                case "instance", "session", "closed": throw Failure.closed
                default: throw Failure.unexpectedReply
                }
            }
            guard head.type == reply else { throw Failure.unexpectedReply }
            return try JSONDecoder().decode(T.self, from: data)
        }
    }

    /// Checks who is on the port before anything is sent.
    private func open(_ socket: any LoopbackSocket) async throws {
        guard let status = try? JSONDecoder().decode(ServerStatus.self, from: await socket.status()),
              status.status == "ready", status.memory_only, status.processing_mode == "split" else {
            throw Failure.wrongProfile
        }
        try check(status.paired_store)
        socket.start()
        try check(try await socket.receive(Acknowledgement.self, type: "connection_ack").paired_store)
    }

    private func check(_ offer: PairedOffer?) throws {
        guard let instance else { return }
        guard let offer, offer.version == 1, offer.instance_id == instance else { throw Failure.wrongInstance }
    }

    /// One request at a time on one socket, so replies cannot be matched to the wrong request.
    private func exchange<T: Sendable>(
        _ body: (any LoopbackSocket, ContinuousClock.Instant) async throws -> T
    ) async throws -> T {
        guard !isClosed else { throw Failure.closed }
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        let expires = ContinuousClock.now + deadline
        let socket: any LoopbackSocket
        if let connection {
            socket = connection
        } else {
            socket = connect(port)
            connection = socket
            do {
                try await attempt(on: socket, until: expires) { socket, _ in try await open(socket) }
            } catch {
                // Nothing was sent, so a later call may try again. The server may still be starting.
                socket.cancel()
                connection = nil
                throw error
            }
            guard !isClosed else { throw Failure.closed }
        }
        do {
            return try await attempt(on: socket, until: expires, body)
        } catch let refusal as BridgeFault {
            throw refusal  // The server answered, so the socket is still in step.
        } catch {
            close()
            throw error
        }
    }

    private func attempt<T: Sendable>(on socket: any LoopbackSocket, until expires: ContinuousClock.Instant,
                                      _ body: (any LoopbackSocket, ContinuousClock.Instant) async throws -> T) async throws -> T {
        let watchdog = Task {
            try await Task.sleep(until: expires, clock: .continuous)
            socket.cancel()
        }
        defer { watchdog.cancel() }
        return try await withTaskCancellationHandler {
            try await body(socket, expires)
        } onCancel: {
            socket.cancel()
        }
    }
}

/// One connection to the server. `read` must throw after `cancel`.
protocol LoopbackSocket: AnyObject, Sendable {
    /// The body of the server's `/status`.
    func status() async throws -> Data
    /// Opens the WebSocket. The first `read` returns the server's acknowledgement.
    func start()
    func write(_ text: String) async throws
    func read() async throws -> Data
    func cancel()
}

extension LoopbackSocket {
    func send(_ packet: some Encodable) async throws {
        try await write(String(decoding: JSONEncoder().encode(packet), as: UTF8.self))
    }

    func receive<T: Decodable>(_ kind: T.Type, type expected: String) async throws -> T {
        let data = try await read()
        let type = try JSONDecoder().decode(Envelope.self, from: data).type
        // The server says "error" when its own validation refuses a packet. Repeating it cannot help.
        if type == "error" { throw BridgeFault.invalid }
        guard type == expected else { throw LoopbackEvidenceStore.Failure.unexpectedReply }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// A private URLSession with no cookies, credentials, proxy, cache or redirects.
final class LoopbackConnection: NSObject, LoopbackSocket, URLSessionTaskDelegate {
    let statusRequest: URLRequest
    var socketRequest: URLRequest? { socket.originalRequest }
    let session: URLSession
    let socket: URLSessionWebSocketTask

    /// Opens nothing until `status` or `start`.
    init(port: UInt16, grant: UUID? = nil) {
        func request(_ address: String) -> URLRequest {
            var request = URLRequest(url: URL(string: address)!)
            if let grant { request.setValue("Bearer \(grant.uuidString.lowercased())", forHTTPHeaderField: "Authorization") }
            return request
        }
        statusRequest = request("http://127.0.0.1:\(port)/status")
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        // The owner applies a deadline to each exchange. A short session timeout would end an idle socket.
        config.timeoutIntervalForRequest = 60 * 60
        config.timeoutIntervalForResource = 60 * 60
        session = URLSession(configuration: config)
        socket = session.webSocketTask(with: request("ws://127.0.0.1:\(port)/ios"))
        socket.maximumMessageSize = 64 * 1024
        super.init()
        socket.delegate = self
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func cancel() {
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func status() async throws -> Data {
        let (bytes, response) = try await session.bytes(for: statusRequest, delegate: self)
        guard response.url == statusRequest.url, (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw LoopbackEvidenceStore.Failure.wrongProfile
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 32 * 1024 else { throw LoopbackEvidenceStore.Failure.wrongProfile }
            data.append(byte)
        }
        return data
    }

    func start() { socket.resume() }

    func write(_ text: String) async throws { try await socket.send(.string(text)) }

    func read() async throws -> Data {
        switch try await socket.receive() {
        case .string(let text): Data(text.utf8)
        case .data(let bytes): bytes
        @unknown default: Data()
        }
    }
}

// The server's /ios messages. server/MEMORY_HANDOFF.md documents the older ones and handoffs/store.md the paired ones.

private struct ServerStatus: Decodable {
    let status: String
    let memory_only: Bool
    let processing_mode: String
    let paired_store: PairedOffer?
}

private struct PairedOffer: Decodable {
    let version: Int
    let instance_id: UUID
}

private struct Acknowledgement: Decodable { let paired_store: PairedOffer? }

private struct Detection: Encodable {
    let label: String
    let confidence: Float
    let bbox: [Float]
}

/// Absent fields are left out of the JSON. IDs are lowercase, the way Python writes them.
private struct PairedPacket: Encodable {
    let type: String
    let instance_id: String
    let device_id: String
    let request_id: String
    var budget_ms = 0
    var timestamp: TimeInterval?
    var detections: [Detection]?
    var question: String?
    var cutoff: TimeInterval?
    let id: UUID

    private enum CodingKeys: String, CodingKey {
        case type, instance_id, device_id, request_id, budget_ms, timestamp, detections, question, cutoff
    }

    init(_ type: String, _ instance: UUID, _ history: String, _ id: UUID) {
        self.type = type
        instance_id = instance.uuidString.lowercased()
        device_id = history
        request_id = id.uuidString.lowercased()
        self.id = id
    }
}

private struct PairedReply: Decodable {
    let type: String
    let request_id: UUID
    let code: String?
}

private struct Envelope: Decodable { let type: String }

private struct FramePacket: Encodable {
    let type = "frame_data"
    let frame_id: String
    let timestamp: TimeInterval
    let device_id: String
    let detections: [Detection]
}

private struct FrameUpdate: Decodable {
    let frame_id: String
    let error: String?
}

private struct FrameDone: Decodable { let frame_id: String }

private struct PromptPacket: Encodable {
    let type = "user_prompt"
    let prompt_id: String
    let question: String
    let timestamp: TimeInterval
    let device_id: String
}

private struct ForgetPacket: Encodable {
    let type = "forget_memory"
    let device_id: String
}

private struct Forgotten: Decodable {
    let deleted: Int

    private enum Keys: String, CodingKey { case deleted }

    init(from decoder: any Decoder) throws {
        deleted = try decoder.container(keyedBy: Keys.self).decode(Int.self, forKey: .deleted)
        guard deleted >= 0 else { throw LoopbackEvidenceStore.Failure.unexpectedReply }
    }
}

private struct PromptReply: Decodable {
    let response_id: String
    let error: String?
    let recall: Recall

    private enum Keys: String, CodingKey { case response_id, error }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        response_id = try values.decode(String.self, forKey: .response_id)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        recall = try Recall(from: decoder)
    }
}

/// An answer with the evidence behind it, in the shape both contracts use.
private struct Recall: Decodable {
    struct Evidence: Decodable {
        let frame_id: UUID
        let timestamp: TimeInterval
        let label: String
        let confidence: Float
        let bbox: NormalizedBox
        let location: FrameRegion
        let near: [String]

        func sighting() throws -> Sighting {
            try Sighting(observationID: frame_id, seenAt: timestamp, label: label, confidence: confidence,
                         box: bbox, region: location, near: near)
        }
    }

    struct Memory: Decodable {
        let status: String
        let last_visible: Evidence?
        let candidates: [Evidence]?
        let claimsCurrentLocation: Bool

        private enum Keys: String, CodingKey { case status, last_visible, candidates, current_location }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            status = try values.decode(String.self, forKey: .status)
            last_visible = try values.decodeIfPresent(Evidence.self, forKey: .last_visible)
            candidates = try values.decodeIfPresent([Evidence].self, forKey: .candidates)
            claimsCurrentLocation = try !values.decodeNil(forKey: .current_location)
        }
    }

    let answer: String
    let memory: Memory

    func checked() throws -> Answer {
        // A past frame cannot show where something is now. Refuse a reply that says it can.
        guard !memory.claimsCurrentLocation else { throw LoopbackEvidenceStore.Failure.unexpectedReply }
        let finding: Answer.Finding
        switch (memory.status, memory.last_visible, memory.candidates ?? []) {
        case ("last_seen", let evidence?, _): finding = .lastSeen(try evidence.sighting())
        case ("ambiguous", nil, let choices): finding = .ambiguous(try choices.map { try $0.sighting() })
        case ("unknown", nil, let none) where none.isEmpty: finding = .unknown
        case ("unsupported", nil, let none) where none.isEmpty: finding = .unsupported
        default: throw LoopbackEvidenceStore.Failure.unexpectedReply
        }
        return try Answer(text: answer, finding: finding)
    }
}
#endif
