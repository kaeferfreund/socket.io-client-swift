# Socket.IO-Client-Swift 18.1.0

Release dated 2026-12-29, distributed through Swift Package Manager with the
immutable [`v18.1.0` tag](https://github.com/kaeferfreund/socket.io-client-swift/releases/tag/v18.1.0).
Requires Swift 6.2 / Xcode 26 or newer; deployment targets remain iOS/tvOS 15, macOS 12 and
watchOS 9. Socket.IO 4 / Engine.IO 4 over polling and WebSocket remain the protocol scope.

18.1.0 contains the fixes of a complete review of the library. No public declaration
was removed or changed, but some behavior now follows the JavaScript client; read
[Updating within 18.x](Guides/Migration.md#updating-within-18x) first. We recommend the
update to everyone, because two of the fixed crashes could be triggered by a server.

## Highlights

- **Crashes.** Deeply nested JSON from a server, a URL that Foundation cannot take apart
  and an acknowledgement answered after its socket was released no longer end the app.
- **Connections.**
  - `disconnect()` followed by `connect()` in the same turn keeps the new connection.
  - Packets and heartbeats continue over polling while a WebSocket upgrade is probed.
  - The heartbeat counts the time the device sleeps.
  - A graceful close waits as long as queued packets make progress.
  - The outgoing WebSocket queue has no default limit any more.
- **Namespaces.** Leaving a namespace before the server has answered no longer ends the
  connection for the others, and joining again as another user cannot mix up both sessions.
  `disconnect()` followed at once by `connect()` is safe for the others too: the client joins
  again once the server has read that it left.
- **Events and acknowledgements.** An event is acknowledged once and only in the session
  it came from. No caller is left waiting when an emit cannot be encoded, the manager is
  released or a namespace is removed.
- **Speed.** Encoding small events is 3–5 times faster, writing the JSON itself 10–12
  times and putting received binary attachments in place 3–83 times. The factors were
  measured against 18.0.0 on one Mac and depend on the payload. The wire format is unchanged.
- **New:** `SocketIOClient.removeAllListeners()`.

See the [CHANGELOG](../CHANGELOG.md) for every change and [PARITY](../PARITY.md) for the
remaining differences to the JavaScript client.

## Known limits

- A custom engine that is not a `SocketEngine` cannot report when the server has read a
  packet. With one, `disconnect()` followed at once by `connect()` on a connected namespace
  can still end the whole connection. The JavaScript client behaves the same.
- When the server needs longer than `connectTimeout` to answer a CONNECT, a new one with
  other credentials is sent anyway. An answer does not say which CONNECT it belongs to, so
  the first may still open the session of the earlier credentials, as in JavaScript.
- The sleep handling is covered by clock tests, not by tests on a physical device.

## Validation

- The release candidate is validated by the repository's release workflow:
  - the native suite and real-server tests;
  - the full suite on the declared `swift-tools-version` floor;
  - independent SPM consumers;
  - Thread Sanitizer and strict concurrency;
  - Apple SDK builds;
  - protocol proofs, parser parity and pinned upstream client suites;
  - documentation checks and repository hygiene.
- `swift package diagnose-api-breaking-changes` reports no breaking change against 18.0.0.
- Before release, the changes went through two rounds of multi-model review by Opus, Codex,
  Gemini, Muse and GLM, with Opus adjudicating the findings.
