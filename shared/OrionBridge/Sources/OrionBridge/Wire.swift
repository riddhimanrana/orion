import CryptoKit
import Foundation

/// Reasons the Mac gives for refusing one request.
public enum BridgeFault: String, Codable, Error, Sendable {
    case notPermitted = "not_permitted"
    case invalid
    /// The observation is not live, or it was captured before a forget.
    case stale
    /// The request ID was already used with different content.
    case conflict
    case busy
    case unavailable

    var isRetryable: Bool { self == .busy || self == .unavailable }
}

public enum BridgeRefusal: String, Codable, Sendable {
    /// Only the phone reports this. An older Mac app never replies to the greeting.
    case noResponse = "no_response"
    case pairMismatch = "pair_mismatch"
    case unsupportedVersion = "unsupported_version"
    case endedByMac = "ended_by_mac"
}

/// Names derived from the pair ID that Signal authenticated. The raw ID stays off the wire and out
/// of the evidence store. These separate histories. They do not authenticate a peer.
struct PairIdentity: Sendable {
    let proof: String
    let history: String

    init(_ pairID: UUID) {
        func digest(_ purpose: String) -> String {
            let input = Data("orion-bridge/\(purpose)/\(pairID.uuidString.lowercased())".utf8)
            return SHA256.hash(data: input).prefix(16).map { String(format: "%02x", $0) }.joined()
        }
        proof = digest("pair")
        history = "orion-pair-" + digest("history")
    }
}

struct Request: Codable, Equatable, Sendable {
    enum Body: Hashable, Sendable {
        case consent(Set<SharingScope>)
        case observe(Observation)
        case ask(Question)
        case forget

        var scope: SharingScope? {
            switch self {
            case .observe: .observations
            case .ask: .questions
            case .consent, .forget: nil
            }
        }
    }

    let id: UUID
    /// Increases for the life of one phone session object, including across reconnects.
    var sequence: Int
    /// Phone wall clock. Compared only with capturedAt, so the two devices' clocks need not agree.
    let sentAt: TimeInterval
    let body: Body
    /// This phone sends a question again under a new number once its owner's choice is newer, so a copy with
    /// the old number is not wanted. An older phone leaves this out, and an older Mac ignores it.
    var renumbers = false

    private enum Keys: String, CodingKey { case id, seq, sent, kind, scopes, observation, question, renumbers }
    private enum Kind: String, Codable { case consent, observe, ask, forget }

    init(id: UUID, sequence: Int, sentAt: TimeInterval, body: Body, renumbers: Bool = false) {
        self.id = id
        self.renumbers = renumbers
        self.sequence = sequence
        self.sentAt = sentAt
        self.body = body
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        id = try values.decode(UUID.self, forKey: .id)
        sequence = try values.decode(Int.self, forKey: .seq)
        sentAt = try values.decode(TimeInterval.self, forKey: .sent)
        renumbers = try values.decodeIfPresent(Bool.self, forKey: .renumbers) ?? false
        body = switch try values.decode(Kind.self, forKey: .kind) {
        case .consent: .consent(try values.decode(Set<SharingScope>.self, forKey: .scopes))
        case .observe: .observe(try values.decode(Observation.self, forKey: .observation))
        case .ask: .ask(try values.decode(Question.self, forKey: .question))
        case .forget: .forget
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        try values.encode(id, forKey: .id)
        try values.encode(sequence, forKey: .seq)
        try values.encode(sentAt, forKey: .sent)
        if renumbers { try values.encode(true, forKey: .renumbers) }
        switch body {
        case .consent(let scopes):
            try values.encode(Kind.consent, forKey: .kind)
            try values.encode(scopes.sorted { $0.rawValue < $1.rawValue }, forKey: .scopes)
        case .observe(let observation):
            try values.encode(Kind.observe, forKey: .kind)
            try values.encode(observation, forKey: .observation)
        case .ask(let question):
            try values.encode(Kind.ask, forKey: .kind)
            try values.encode(question, forKey: .question)
        case .forget:
            try values.encode(Kind.forget, forKey: .kind)
        }
    }
}

enum Reply: Hashable, Sendable {
    case sharing(Set<SharingScope>)
    case recorded
    case answer(Answer)
    case forgotten(Int)

    func fits(_ body: Request.Body) -> Bool {
        switch (self, body) {
        case (.sharing, .consent), (.recorded, .observe), (.answer, .ask), (.forgotten, .forget): true
        default: false
        }
    }
}

enum Message: Equatable, Sendable {
    // Phone to Mac
    case hello(pair: String, scopes: Set<SharingScope>)
    case request(Request)
    // Mac to phone
    case welcome(scopes: Set<SharingScope>, window: Int)
    case refuse(BridgeRefusal)
    case ack(UUID)
    case result(UUID, Reply)
    case fault(UUID, BridgeFault)
    case scopes(Set<SharingScope>)
    // Either way
    case bye
}

struct Frame: Codable, Equatable, Sendable {
    static let version = 1
    static let byteLimit = 16 * 1024
    /// Lets each app route bridge frames ahead of its ping, pong, ack and P2PMessage handling.
    static let magic = Data("ORB1".utf8)

    let session: UUID
    let message: Message

    enum Failure: Error, Equatable {
        case malformed, tooLarge
        case unsupportedVersion(session: UUID)
    }

    private struct Header: Decodable {
        let v: Int
        let session: UUID
    }

    static func isBridge(_ data: Data) -> Bool { data.starts(with: magic) }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try Self.magic + encoder.encode(self)
        guard data.count <= Self.byteLimit else { throw Failure.tooLarge }
        return data
    }

    static func decoded(_ data: Data) throws -> Frame {
        guard data.count <= byteLimit else { throw Failure.tooLarge }
        guard isBridge(data) else { throw Failure.malformed }
        let body = Data(data.dropFirst(magic.count))
        guard let header = try? JSONDecoder().decode(Header.self, from: body) else { throw Failure.malformed }
        guard header.v == version else { throw Failure.unsupportedVersion(session: header.session) }
        guard let frame = try? JSONDecoder().decode(Frame.self, from: body) else { throw Failure.malformed }
        return frame
    }

    private enum Keys: String, CodingKey {
        case v, session, type, pair, scopes, window, reason, request, id, reply, answer, deleted, fault
    }
    private enum Kind: String, Codable { case hello, request, welcome, refuse, ack, result, fault, scopes, bye }
    private enum ReplyKind: String, Codable { case sharing, recorded, answer, forgotten }

    init(session: UUID, message: Message) {
        self.session = session
        self.message = message
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        session = try values.decode(UUID.self, forKey: .session)
        func scopes() throws -> Set<SharingScope> { try values.decode(Set<SharingScope>.self, forKey: .scopes) }
        func id() throws -> UUID { try values.decode(UUID.self, forKey: .id) }
        switch try values.decode(Kind.self, forKey: .type) {
        case .hello: message = .hello(pair: try values.decode(String.self, forKey: .pair), scopes: try scopes())
        case .request: message = .request(try values.decode(Request.self, forKey: .request))
        case .welcome: message = .welcome(scopes: try scopes(), window: try values.decode(Int.self, forKey: .window))
        case .refuse: message = .refuse(try values.decode(BridgeRefusal.self, forKey: .reason))
        case .ack: message = .ack(try id())
        case .fault: message = .fault(try id(), try values.decode(BridgeFault.self, forKey: .fault))
        case .scopes: message = .scopes(try scopes())
        case .bye: message = .bye
        case .result:
            let reply: Reply = switch try values.decode(ReplyKind.self, forKey: .reply) {
            case .sharing: .sharing(try scopes())
            case .recorded: .recorded
            case .answer: .answer(try values.decode(Answer.self, forKey: .answer))
            case .forgotten: .forgotten(try values.decode(Int.self, forKey: .deleted))
            }
            message = .result(try id(), reply)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        try values.encode(Self.version, forKey: .v)
        try values.encode(session, forKey: .session)
        func put(_ scopes: Set<SharingScope>) throws {
            try values.encode(scopes.sorted { $0.rawValue < $1.rawValue }, forKey: .scopes)
        }
        func put(_ kind: Kind) throws { try values.encode(kind, forKey: .type) }
        switch message {
        case .hello(let pair, let scopes):
            try put(.hello)
            try values.encode(pair, forKey: .pair)
            try put(scopes)
        case .request(let request):
            try put(.request)
            try values.encode(request, forKey: .request)
        case .welcome(let scopes, let window):
            try put(.welcome)
            try put(scopes)
            try values.encode(window, forKey: .window)
        case .refuse(let reason):
            try put(.refuse)
            try values.encode(reason, forKey: .reason)
        case .ack(let id):
            try put(.ack)
            try values.encode(id, forKey: .id)
        case .fault(let id, let fault):
            try put(.fault)
            try values.encode(id, forKey: .id)
            try values.encode(fault, forKey: .fault)
        case .scopes(let scopes):
            try put(.scopes)
            try put(scopes)
        case .bye:
            try put(.bye)
        case .result(let id, let reply):
            try put(.result)
            try values.encode(id, forKey: .id)
            switch reply {
            case .sharing(let scopes):
                try values.encode(ReplyKind.sharing, forKey: .reply)
                try put(scopes)
            case .recorded:
                try values.encode(ReplyKind.recorded, forKey: .reply)
            case .answer(let answer):
                try values.encode(ReplyKind.answer, forKey: .reply)
                try values.encode(answer, forKey: .answer)
            case .forgotten(let count):
                try values.encode(ReplyKind.forgotten, forKey: .reply)
                try values.encode(count, forKey: .deleted)
            }
        }
    }
}
