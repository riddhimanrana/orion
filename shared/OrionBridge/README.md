# OrionBridge

Sends live object observations and typed questions from a paired iPhone to the memory-only Orion server on the Mac, over the WebRTC `control` data channel the two apps already open. It adds no listener and no pairing step. Sharing starts off on both sides.

Neither app links this package yet. The tests use an in-memory channel. No test here covers a real WebRTC data channel, a phone or a simulator.

## Products

- `OrionBridge` has the wire format and both session actors. Link it in both apps. It needs iOS 18 or macOS 15.
- `OrionBridgeLoopback` is macOS only. It connects to the Python server at `127.0.0.1` and refuses a server that does not report the memory-only split profile. One store uses one connection and never redials after losing it.
- `Integration/DataChannelTransport.swift` wraps `RTCDataChannel`. Add the file to both app targets. It stays outside the package so the package needs no WebRTC binary.
- `Integration/Tests/run.sh` runs that wrapper with both bridges and an in-memory stand-in for WebRTC. It opens no socket. Do not add `Integration/Tests` to an app.

## API

```swift
// Phone
let phone = PhoneBridge(pairID: pair.id, labels: NetworkDetection.supportedLabels)
await phone.run(on: link)                                  // returns when the channel closes
let accepted = try await phone.setSharing([.observations, .questions])
try await phone.share(observation)                         // live frames only
let answer = try await phone.ask(Question("Where is the cup?"))
let erased = try await phone.forget()
await phone.end()
for await status in phone.statusUpdates { }                // one observer

// Mac
let store = try LoopbackEvidenceStore(port: 8000)
let mac = MacBridge(pairID: pairID, labels: sameLabels, store: store)
await mac.run(on: link)
await mac.setAccepting([.observations, .questions])
await mac.end()
```

## Protocol version 1

Every frame is `ORB1` followed by JSON of at most 16 KiB, sent as binary. A changed byte in the fixed-bytes test needs a new version number.

1. The phone sends `hello` with a new session ID, a digest of the pair ID and the scopes its owner turned on. The Mac replies `welcome` or `refuse`.
2. The phone sends `request`. The Mac replies `ack` on receipt, then `result` or `fault` with the same request ID.
3. The Mac sends `scopes` when its owner changes what it accepts. Either side sends `bye` to end.

| Rule | Limit |
| --- | --- |
| Requests in flight | 4, of which 2 observations. A sharing choice or forget does not wait for one of these places. |
| Observations waiting on the phone | 2. A newer frame replaces the oldest. |
| Questions pending | 4 |
| Mac queue | 8, run one at a time. Of these at most 2 are observations, and a newer frame replaces the oldest. |
| Incoming frames held per channel | 64. The oldest is dropped. |
| Buffered bytes before sending pauses | 64 KiB |
| Oldest frame that counts as live | 10 s |
| Deadlines | observation 4 s, question 12 s, consent and forget 8 s, handshake 8 s, Mac store 5 s |
| Retry | 0.5 s doubling to 2 s, with jitter |
| Unconfirmed or unaccepted choice | repeated every 5 s while connected |
| Reconnect grace | 20 s from the lost session, on each side. After that each owner must choose again. |
| Duplicate memory on the Mac | 30 s and 1,024 requests. Past that it answers `busy`, except to forget. |

- Only scopes both owners turned on leave the phone. The Mac checks permission, vocabulary, age and IDs again.
- When a third observation arrives, the Mac calls the oldest waiting one `stale` and refuses later copies of it.
- A retry with the same ID runs once. The same ID with other content gets `conflict`.
- After any change to what the phone shares, the Mac answers `busy` to older questions still waiting. The phone repeats one only if the owner still wants it, so a withdrawn question does not run or delay the next one. The repeat can add about 0.6 s. It has a new sequence number and the same ID. The phone marks its questions with `renumbers`, and the Mac answers `busy` to a marked one that is older than the latest choice, so a late copy of a withdrawn question does not run either. An older phone sends no mark, and there a late copy can still run once, unseen. An older Mac ignores the mark.
- After a question the phone has sent is cancelled or times out, the phone repeats its current choice, so the Mac drops that question if it is still waiting. A frame waiting on the Mac at that moment is dropped too.
- A question survives a reconnect inside the grace period. Waiting observations do not, even when a new link replaces one that never reported closing.
- On the Mac only the paired phone's greeting stops the grace period. A new link that stays silent does not. A choice made on the Mac during the period ends with it.
- The phone repeats its owner's sharing choice until the Mac confirms it, even if the caller stopped waiting. It also asks again while the Mac accepts less than the owner turned on, because the Mac's notice can be lost.
- The Mac's messages about sharing do not say when they were written. So a notice can only end sharing on the phone. When a notice offers more, the phone asks the Mac at once and uses the reply. If a narrower notice arrives while a reply is on its way, the phone keeps the narrower state and asks again, so `setSharing` may take one more round trip. This needs no new field and works with an older Mac. An older phone still believes the last notice it receives.
- On the apps' ordered, reliable channel the phone stops sharing when the Mac's notice arrives. A frame sent before that is refused by the Mac. If a channel reorders or repeats messages, an old message still cannot turn a scope back on after the phone has read the withdrawal. No rule helps before that: if the withdrawal is late or lost, the phone can send a frame, and the Mac refuses it and says so.
- If the channel is full or refuses the Mac's notice of what it accepts, the Mac sends its current choice again after 0.5 s until the channel takes it. The phone cannot ask, because it does not know the Mac changed anything.
- The Mac refuses a frame sent before the phone's latest choice, so a delayed frame cannot enter a later sharing period. A frame still waiting on the phone or the Mac when the owner changes a choice may be dropped.
- Forget covers this pair's history on the Mac. Both sides refuse a frame captured at or before it for as long as their bridge object lives, through reconnects, expired consent and `end()`. The phone's own history is separate.
- New frames and questions wait on the phone until a forget ends, so a forget that has to be retried cannot erase a newer confirmed frame. A frame that waits past its 4 second limit is dropped. Questions asked before the forget fail with `superseded`. The Mac drops any of those still waiting, so only the store call already running or an earlier forget can go first.
- Cancelling the task that runs `run(on:)` sends `bye` if the channel is still open. A phone told this turns sharing off, and its owner must choose again. A Mac told this keeps its choice for the reconnect grace period. A link that only closes sends nothing. Each session needs a new channel, so do not run a second link on the one that is still open.
- Cancelling any other call stops only its wait. A sharing choice or forget it already made still reaches the Mac.
- That cutoff uses the phone's clock and lives in memory. It also covers the newest frame the phone shared, in case the clock moved back before the forget. If the clock was ahead for either and is then corrected, new frames get `notLive` until it passes the old time. A new `MacBridge` starts without a cutoff, and a phone that lies about capture times can evade it.
- Once a forget finishes, the Mac refuses an older one from the same session, whether it arrives late or is already waiting, because it could only erase newer frames. It also refuses a late copy of the finished one after a newer frame.
- A forget the Mac has acknowledged runs even if the link drops or either side ends first. It is lost if its store call fails after the phone has gone, or if the app releases the `MacBridge` or closes the store before it runs.
- With `LoopbackEvidenceStore(port:)`, a write still running in the server when the Mac app restarts or changes the pair can land after a later forget. The paired store refuses it, because the server keeps the cutoff.
- A `MacBridge` refuses packets from the last 64 sessions it ended. A new `MacBridge` does not know them, so each app must keep checking that a message came from the channel its link belongs to.
- `EvidenceStore.forget(_:history:)` receives an `Erasure` with the phone's request ID and time. A store that keeps them can survive a retry and a restart. A store with only `forget(history:)` works as before. `LoopbackEvidenceStore(port:)` is one of those. The paired initializer keeps both.
- An answer has no field for a current location. The Mac adapter refuses a server reply that claims one.
- The digest separates histories. It does not authenticate anyone. Signal and DTLS do that.

## Paired store

The Mac app starts a memory-only server for itself, then connects with:

```swift
let store = try LoopbackEvidenceStore(port: port, instance: instance, grant: grant)
```

| Value | Where it comes from |
| --- | --- |
| `port`, `instance` | Reported by the launched process to its launcher, for example over its output pipe. Never read the instance from `/status`, because any program on that port could name itself. |
| `grant` | A new random UUID the launcher makes for each child and passes to it privately. It must differ from `instance`. |
| history | `MacBridge.history(for: pairID)`. The launcher tells the server to accept only this one. |

- The grant is sent as `Authorization: Bearer <lowercase UUID>` on `/status` and on the WebSocket request. It never goes in a URL, message or error. It reaches the program on that port before the instance is checked, so use a grant for one child only.
- Both `/status` and `connection_ack` must carry `"paired_store": {"version": 1, "instance_id": "<uuid>"}` with the expected ID. Otherwise the store throws `wrongInstance` and sends no evidence, question or forget.
- Each request says how many milliseconds the server has left. The adapter keeps 200 ms of its 4 seconds for the reply.
- `stale`, `invalid` and `conflict` are final. `expired` and `unavailable` are retried. `instance`, `session`, `closed` or a reply that does not match closes the store for good.
- One store serves one history. It never falls back to the older messages, and it refuses `forget(history:)`.
- To recover from a lost connection to the same server, make a new store with the same values and call `mac.replaceStore(with:)`. A restarted server has a new instance and no evidence. Call `mac.end()`, get the owner's approval again, then use new values.

`LoopbackEvidenceStore(port:)` keeps the older messages and sends no grant.

## Wiring the iPhone app

These integration steps assume the app already correlates heartbeat replies. Check that support before wiring the channel.

1. Keep the current link where the nonisolated delegate can read it, for example `private nonisolated let bridge = Mutex<BridgeLink?>(nil)`.
2. In `dataChannel(_:didReceiveMessageWith:)` make this the first statement, before `Task { @MainActor in`. The existing guard drops binary messages, and a hop per message can reorder them.

   ```swift
   if bridge.withLock({ $0 })?.receive(buffer.data) == true { return }
   ```

3. When `control` first opens, create one `BridgeLink(transport: DataChannelTransport(channel))`, store it, then start `Task { await phone.run(on: link) }`.
4. `close()` clears `control?.delegate` before it closes the channel, so no state callback arrives. Call `close()` on the link there.
5. Call `phone.end()` on Disconnect, on background, on sign-out and when `DeviceManager.activePair` changes. For a dropped connection close only the link, which keeps the 20 second grace period.
6. Build `Observation` from an accepted `MemoryFrame` with source `.camera`. Reuse its `id`, `date` and objects. Never send `.sample` frames or anything read from `HistoryArchive`.

Leave the heartbeat alone. The bridge sends no pings and does not read pongs. `receive` returns false for `ping`, `pong`, `ack` and `P2PMessage`, so they reach the existing code.

## Wiring the Mac app

1. In the data channel delegate, call `receive` before the `P2PMessage` decode and before the line that prints incoming text. Otherwise a question could reach the log.
2. Create the link only for the channel labeled `control`. The Mac also opens `orion-data`, which the phone ignores.
3. Take `pairID` from the Mac's own signaling token. `SignalingClient.pairId` is private today, so it needs a read-only accessor. Never use an ID the phone sends.
4. Add a visible switch that calls `setAccepting`. Leave it off by default.
5. Call `mac.end()` on Disconnect and when the pair changes. Close the link in `disconnect()`.
6. Start the server and create its store. See [Paired store](#paired-store) for the contract to use with a server the app starts. Use `LoopbackEvidenceStore(port:)` only with a compatible, manually started memory server.
7. When `store.isClosed` is true and the app did not start the server itself, call `mac.end()`. After the owner restarts or confirms the server, create a new store and pass it to `mac.replaceStore(with:)`. Keep the same `MacBridge`, because a new one forgets the cutoff. The bridge ignores anything the old store still returns. Frames confirmed before the swap are not copied. A different Orion server on the same port would accept a forget, erase nothing of this pair's and report success. The server has no instance ID, so the adapter cannot tell two apart on a first connection.

## Tests

These run in memory and open no sockets.

```sh
swift test --package-path shared/OrionBridge -j 2 --filter '^OrionBridgeTests\.'
swift test --package-path shared/OrionBridge -j 2 --filter '^OrionBridgeLoopbackTests\.(StoreTests|PairedTests)'
```

`LoopbackTests` starts this checkout's Python server on a port the system picks at `127.0.0.1`. It skips unless `ORION_BRIDGE_REQUIRE_SERVER=1`. It closes its store before the server gives up the port. It requires a compatible memory server. The in-memory tests run independently.
