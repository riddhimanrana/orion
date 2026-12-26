import Foundation
import Synchronization
import Testing
@testable import OrionBridge

/// Refuses every question with one code and counts how often it was asked.
private actor RefusingStore: EvidenceStore {
    let fault: BridgeFault
    private(set) var asked = 0
    init(_ fault: BridgeFault) { self.fault = fault }
    func record(_ observation: Observation, history: String) async throws { throw fault }
    func answer(_ question: Question, history: String) async throws -> Answer { asked += 1; throw fault }
    func forget(history: String) async throws -> Int { throw fault }
}

/// A Mac that accepts every scope, whatever the phone offered.
private final class GreedyMac: BridgeTransport {
    private let peer = Mutex(Peer())
    var bufferedBytes: Int { 0 }
    func connect(_ link: BridgeLink) { peer.withLock { $0.link = link } }
    func send(_ data: Data) -> Bool {
        guard let frame = try? Frame.decoded(data) else { return false }
        let all = Set(SharingScope.allCases)
        let reply: Message
        switch frame.message {
        case .hello: reply = .welcome(scopes: all, window: 4)
        case .request(let request): reply = .result(request.id, .sharing(all))
        default: return true
        }
        guard let bytes = try? Frame(session: frame.session, message: reply).encoded() else { return false }
        return peer.withLock { $0.link?.receive(bytes) } ?? false
    }
}

private enum Next<Value: Sendable & Equatable>: Equatable, Sendable { case value(Value), ended, nothing }

/// The next value of a stream. A stream that stays silent gives `nothing` instead of blocking the test.
private func next<Value: Sendable & Equatable>(_ stream: AsyncStream<Value>) async -> Next<Value> {
    let reader = Task { () -> Value? in
        for await value in stream { return value }
        return nil
    }
    let timer = Task {
        try await Task.sleep(for: .seconds(1))
        reader.cancel()
    }
    defer { timer.cancel() }
    if let value = await reader.value { return .value(value) }
    return reader.isCancelled ? .nothing : .ended
}

extension BridgeTests {
    /// The iPhone starts watching for a withdrawal only after consent, so one just before that must show at once.
    @Test func `a new observer sees a withdrawal that came before it`() async throws {
        _ = try await connect()
        await mac.setAccepting([.observations, .questions])
        try await phone.setSharing([.observations, .questions])
        await mac.setAccepting([])
        try await until { await phone.status.active.isEmpty }
        let (onPhone, onMac) = (await phone.status, await mac.status)
        #expect(await next(phone.statusUpdates) == .value(onPhone))
        #expect(await next(mac.statusUpdates) == .value(onMac))
        #expect(onPhone.phase == .ready && onMac.accepting.isEmpty)
    }

    @Test func `a slow observer sees only the newest status`() async throws {
        let (slowPhone, slowMac) = (phone.statusUpdates, mac.statusUpdates)
        _ = try await connect()
        await mac.setAccepting([.questions])
        try await phone.setSharing([.questions])
        #expect(await next(slowPhone) == .value(await phone.status))
        #expect(await next(slowMac) == .value(await mac.status))
    }

    @Test func `the Mac sends nothing into a full channel and answers once it drains`() async throws {
        let (_, link, _) = try await connect()
        await mac.setAccepting([.questions])
        try await phone.setSharing([.questions])
        let pipe = try #require(link.transport as? Pipe)
        pipe.block(true)
        await #expect(throws: BridgeError.timedOut) { try await phone.ask(Question("Where is the cup?")) }
        #expect(await mac.status.answered == 1)  // The store answered. Only the reply was held back.
        pipe.block(false)
        #expect(try await phone.ask(Question("Where is the cup?")).text == "0 frames")
    }

    /// Reported as `unavailable`, these would be asked again until the deadline.
    @Test(arguments: [BridgeFault.stale, .invalid, .conflict])
    func `a store's refusal reaches the phone unchanged and is not repeated`(fault: BridgeFault) async throws {
        let refusing = RefusingStore(fault)
        await mac.replaceStore(with: refusing)
        _ = try await connect()
        await mac.setAccepting([.questions])
        try await phone.setSharing([.questions])
        await #expect(throws: BridgeError.rejected(fault)) { try await phone.ask(Question("Where is the cup?")) }
        #expect(await refusing.asked == 1)
    }

    @Test func `a Mac that claims more scopes gets only what the owner chose`() async throws {
        let transport = GreedyMac()
        let link = BridgeLink(transport: transport)
        transport.connect(link)
        Task { await phone.run(on: link) }
        try await until { await phone.status.phase == .ready }
        #expect(await phone.status.active.isEmpty)
        #expect(try await phone.setSharing([.questions]) == [.questions])
        #expect(await phone.status.active == [.questions])
        let frame = try observation(at: now())
        await #expect(throws: BridgeError.notShared(.observations)) { try await phone.share(frame) }
        await phone.end()
    }

    @Test func `a link serves one session`() {
        let link = BridgeLink(transport: SilentTransport())
        #expect(link.claim() != nil)
        #expect(link.claim() == nil)
    }

    @Test func `status streams end with their bridge`() async {
        let feed = StatusFeed<Int>()
        let early = feed.stream()
        feed.finish()
        #expect(await next(early) == .ended)
        #expect(await next(feed.stream()) == .ended)
    }
}

/// The phone shows what the Mac sends, so each limit applies when a reply is decoded too.
struct EvidenceLimitTests {
    private let box = try! NormalizedBox([0.25, 0.25, 0.5, 0.5])

    private func sighting(at time: TimeInterval = 5, _ label: String = "cup", _ confidence: Float = 1,
                          near: [String] = []) throws -> Sighting {
        try Sighting(observationID: UUID(), seenAt: time, label: label, confidence: confidence, box: box,
                     region: .center, near: near)
    }

    @Test func `the limits themselves are allowed`() throws {
        _ = try sighting(at: 0, String(repeating: "a", count: 32), 1, near: ["cup", "book", "cup", "book"])
        _ = try Answer(text: String(repeating: "a", count: 2000), finding: .unknown)
        _ = try Answer(text: "a\nb", finding: .ambiguous(Array(repeating: sighting(), count: 4)))
    }

    @Test(arguments: [[0, 0.5, 1, 0.5], [0, 0.6, 1, 0.5]] as [[Float]]) func `a box needs height`(values: [Float]) {
        #expect(throws: InvalidEvidence(field: "box")) { try NormalizedBox(values) }
    }

    @Test(arguments: [0, -0.5, 1.5, .nan, .infinity] as [Float]) func `confidence is above 0 and at most 1`(value: Float) {
        #expect(throws: InvalidEvidence(field: "confidence")) {
            try ObservedObject(label: "cup", confidence: value, box: box)
        }
        #expect(throws: InvalidEvidence(field: "confidence")) { try sighting("cup", value) }
    }

    @Test func `a sighting needs a real time and plain labels`() {
        for time in [-1, .nan, .infinity, 1e15] as [TimeInterval] {
            #expect(throws: InvalidEvidence(field: "seenAt")) { try sighting(at: time) }
        }
        for label in ["", "Cup", "cup #7", String(repeating: "a", count: 33)] {
            #expect(throws: InvalidEvidence(field: "label")) { try sighting(label) }
            #expect(throws: InvalidEvidence(field: "near")) { try sighting(near: ["book", label]) }
        }
        #expect(throws: InvalidEvidence(field: "near")) { try sighting(near: Array(repeating: "cup", count: 5)) }
    }

    @Test func `an answer is short plain text`() {
        for text in ["", String(repeating: "a", count: 2001), "a\u{1B}[2J", "a\u{0}", "a\tb"] {
            #expect(throws: InvalidEvidence(field: "answer")) { try Answer(text: text, finding: .unknown) }
        }
    }

    /// Dropping the extra sightings would hide a choice from the owner.
    @Test(arguments: [("last_seen", 0), ("last_seen", 2), ("ambiguous", 1), ("ambiguous", 5), ("unknown", 1),
                      ("unsupported", 1), ("current", 1)])
    func `a status must match its sightings`(status: String, count: Int) throws {
        let hits = try JSONEncoder().encode(Array(repeating: sighting(), count: count))
        let data = Data(#"{"text":"x","status":"\#(status)","sightings":\#(String(decoding: hits, as: UTF8.self))}"#.utf8)
        #expect(throws: InvalidEvidence.self) { try JSONDecoder().decode(Answer.self, from: data) }
    }
}
