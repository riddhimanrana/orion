import Foundation
import Testing
@testable import OrionBridge

@Test(arguments: [true, false]) func queuedOlderForget(newerSucceeded: Bool) throws {
    var mac = MacSession(pair: PairIdentity(pairA), limits: BridgeLimits(labels: labels))
    let (now, session) = (Moment.now, UUID())
    func send(_ message: Message) throws {
        mac.receive(try Frame(session: session, message: message).encoded(), at: now)
    }
    mac.setAccepting([.observations])
    mac.attach(at: now)
    try send(.hello(pair: PairIdentity(pairA).proof, scopes: [.observations]))
    let older = Request(id: UUID(), sequence: 1, sentAt: now.wall - 2, body: .forget)
    let newer = Request(id: UUID(), sequence: 2, sentAt: now.wall - 1, body: .forget)
    try send(.request(newer))
    let job = try #require(mac.poll(at: now).start)
    let frame = try observation(at: now.wall)
    try send(.request(Request(id: frame.id, sequence: 3, sentAt: now.wall, body: .observe(frame))))
    try send(.request(older))
    #expect(mac.poll(at: now).start == nil)
    mac.finish(job, newerSucceeded ? .success(.forgotten(1)) : .failure(.unavailable), at: now)
    let recording = try #require(mac.poll(at: now).start)
    #expect(recording.request.id == frame.id)
    mac.finish(recording, .success(.recorded), at: now)
    let last = mac.poll(at: now)
    #expect(last.start?.request.id == (newerSucceeded ? nil : older.id))
}
