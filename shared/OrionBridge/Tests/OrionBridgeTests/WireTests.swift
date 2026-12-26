import Foundation
import Testing
@testable import OrionBridge

let labels: Set<String> = ["cup", "book", "bottle"]
let pairA = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
let pairB = UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!

func object(_ label: String = "cup", x: Float = 0.1) throws -> ObservedObject {
    try ObservedObject(label: label, confidence: 0.9, box: NormalizedBox([x, 0.4, x + 0.2, 0.6]))
}

func observation(at time: TimeInterval, id: UUID = UUID(), _ objects: [ObservedObject]? = nil) throws -> Observation {
    try Observation(id: id, capturedAt: time, objects: objects ?? [object()])
}

func answer(_ text: String = "No evidence.") throws -> Answer { try Answer(text: text, finding: .unknown) }

struct WireTests {
    let session = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    let id = UUID(uuidString: "66666666-7777-4888-8999-AAAAAAAAAAAA")!

    /// The two apps ship separately. A changed byte here needs a new version, not a new baseline.
    @Test func `version 1 bytes stay fixed`() throws {
        let box = try NormalizedBox([0.25, 0.5, 0.5, 0.75])
        let frame = try Observation(id: id, capturedAt: 1_700_000_000.5,
                                    objects: [ObservedObject(label: "cup", confidence: 0.5, box: box)])
        let request = Request(id: id, sequence: 3, sentAt: 1_700_000_001, body: .observe(frame))
        let sighting = try Sighting(observationID: id, seenAt: 1_700_000_000.5, label: "cup", confidence: 0.5,
                                    box: box, region: .topRight, near: ["book"])
        let reply = Reply.answer(try Answer(text: "Seen.", finding: .lastSeen(sighting)))
        let s = "\"session\":\"\(session)\""
        let expected: [(Message, String)] = [
            (.hello(pair: "abc", scopes: [.questions, .observations]),
             "{\"pair\":\"abc\",\"scopes\":[\"observations\",\"questions\"],\(s),\"type\":\"hello\",\"v\":1}"),
            (.welcome(scopes: [], window: 4), "{\"scopes\":[],\(s),\"type\":\"welcome\",\"v\":1,\"window\":4}"),
            (.ack(id), "{\"id\":\"\(id)\",\(s),\"type\":\"ack\",\"v\":1}"),
            (.fault(id, .notPermitted), "{\"fault\":\"not_permitted\",\"id\":\"\(id)\",\(s),\"type\":\"fault\",\"v\":1}"),
            (.request(request), "{\"request\":{\"id\":\"\(id)\",\"kind\":\"observe\",\"observation\":{\"capturedAt\":1700000000.5,\"id\":\"\(id)\",\"objects\":[{\"box\":[0.25,0.5,0.5,0.75],\"confidence\":0.5,\"label\":\"cup\"}]},\"sent\":1700000001,\"seq\":3},\(s),\"type\":\"request\",\"v\":1}"),
            (.result(id, reply), "{\"answer\":{\"sightings\":[{\"box\":[0.25,0.5,0.5,0.75],\"confidence\":0.5,\"label\":\"cup\",\"near\":[\"book\"],\"observationID\":\"\(id)\",\"region\":\"top right\",\"seenAt\":1700000000.5}],\"status\":\"last_seen\",\"text\":\"Seen.\"},\"id\":\"\(id)\",\"reply\":\"answer\",\(s),\"type\":\"result\",\"v\":1}")
        ]
        for (message, json) in expected {
            let data = try Frame(session: session, message: message).encoded()
            #expect(String(decoding: data, as: UTF8.self) == "ORB1" + json)
        }
    }

    @Test func `every message survives a round trip`() throws {
        let box = try NormalizedBox([0, 0, 1, 1])
        let seen = try Sighting(observationID: id, seenAt: 5, label: "cup", confidence: 1, box: box, region: .left, near: [])
        let bodies: [Request.Body] = [.consent([.questions]), .consent([]), .observe(try observation(at: 5, [])),
                                      .ask(try Question("Where is \"my\" cup? ☕️")), .forget]
        let replies: [Reply] = [.sharing([.observations]), .recorded, .forgotten(3),
                                .answer(try Answer(text: "a\nb", finding: .ambiguous([seen, seen]))),
                                .answer(try Answer(text: "x", finding: .unsupported))]
        let messages: [Message] = bodies.map { .request(Request(id: id, sequence: 1, sentAt: 6, body: $0)) }
            + replies.map { .result(id, $0) }
            + [.refuse(.pairMismatch), .scopes([.observations]), .bye, .ack(id), .hello(pair: "p", scopes: [])]
        for message in messages {
            let frame = Frame(session: session, message: message)
            #expect(try Frame.decoded(frame.encoded()) == frame)
        }
    }

    @Test func `the largest allowed values fit one frame`() throws {
        let label = String(repeating: "z", count: 32)
        let box = try NormalizedBox([0.12345678, 0.12345678, 0.87654321, 0.87654321])
        let objects = try (0..<Observation.objectLimit).map { _ in
            try ObservedObject(label: label, confidence: 0.12345678, box: box)
        }
        let quotes = try Question(String(repeating: "\"", count: 1000))
        let seen = try Sighting(observationID: id, seenAt: 1_700_000_000.123456, label: label, confidence: 0.12345678,
                                box: box, region: .bottomRight, near: Array(repeating: label, count: 4))
        let long = try Answer(text: String(repeating: "\"", count: 2000), finding: .ambiguous([seen, seen, seen, seen]))
        for message in [Message.request(Request(id: id, sequence: .max, sentAt: 1_700_000_000.123456,
                                                body: .observe(try observation(at: 5, objects)))),
                        .request(Request(id: id, sequence: .max, sentAt: 5, body: .ask(quotes))),
                        .result(id, .answer(long))] {
            #expect(try Frame(session: session, message: message).encoded().count < Frame.byteLimit)
        }
    }

    @Test func `invalid evidence cannot be built or decoded`() throws {
        for box: [Float] in [[], [0, 0, 1], [0.5, 0, 0.5, 1], [0, 0, 1.1, 1], [-0.1, 0, 1, 1], [0, .nan, 1, 1], [10, 20, 90, 95]] {
            #expect(throws: InvalidEvidence.self) { try NormalizedBox(box) }
        }
        for label in ["", " cup", "Cup", "cup #7", "a\nb", String(repeating: "a", count: 33)] {
            #expect(throws: InvalidEvidence.self) { try object(label) }
        }
        for text in ["", "  \n", "a\u{0}b", String(repeating: "a", count: 1001)] {
            #expect(throws: InvalidEvidence.self) { try Question(text) }
        }
        #expect(throws: InvalidEvidence.self) { try observation(at: .infinity) }
        #expect(throws: InvalidEvidence.self) { try observation(at: 1, Array(repeating: object(), count: 13)) }
        #expect(throws: InvalidEvidence.self) { try Answer(text: "Which?", finding: .ambiguous([])) }

        let good = String(decoding: try Frame(session: session, message: .request(
            Request(id: id, sequence: 1, sentAt: 5, body: .observe(observation(at: 5))))).encoded(), as: UTF8.self)
        for (old, new) in [("\"cup\"", "\"Jane Doe\""), ("\"v\":1", "\"v\":\"1\""), ("\"observe\"", "\"upload\""),
                           ("\"capturedAt\":5", "\"capturedAt\":-5"), ("[0.1,", "[9,")] {
            #expect(good.contains(old))
            #expect(throws: Frame.Failure.malformed) { try Frame.decoded(Data(good.replacing(old, with: new).utf8)) }
        }
    }

    @Test func `frame size and prefix are checked in both directions`() throws {
        let good = try Frame(session: session, message: .bye).encoded()
        #expect(throws: Frame.Failure.malformed) { try Frame.decoded(Data("XXXX".utf8) + good.dropFirst(4)) }
        let padded = good + Data(repeating: 0x20, count: Frame.byteLimit - good.count)
        #expect(try Frame.decoded(padded).message == .bye)
        #expect(throws: Frame.Failure.tooLarge) { try Frame.decoded(padded + Data([0x20])) }
        let long = Message.hello(pair: String(repeating: "a", count: Frame.byteLimit), scopes: [])
        #expect(throws: Frame.Failure.tooLarge) { try Frame(session: session, message: long).encoded() }
    }

    @Test func `other traffic on the control channel is left alone`() {
        let link = BridgeLink(transport: SilentTransport())
        for text in ["ping", "pong", "ack", "", "ORB", "{\"v\":1,\"type\":\"ping\"}"] {
            #expect(!link.receive(Data(text.utf8)))
        }
        // An oversized or broken bridge frame still belongs to the bridge, so the app never logs it.
        #expect(link.receive(Frame.magic + Data(count: Frame.byteLimit)))
        #expect(link.receive(Data("ORB1 not json".utf8)))
    }

    @Test func `pair names are stable, separate and never the raw ID`() {
        let (a, b) = (PairIdentity(pairA), PairIdentity(pairB))
        #expect(a.history == PairIdentity(pairA).history)
        #expect(Set([a.history, a.proof, b.history, b.proof]).count == 4)
        #expect(!a.history.lowercased().contains(pairA.uuidString.lowercased()))
        #expect(!a.history.contains(a.proof))
    }
}

struct SilentTransport: BridgeTransport {
    var bufferedBytes: Int { 0 }
    func send(_ frame: Data) -> Bool { false }
}
