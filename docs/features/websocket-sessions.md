# WebSocket sessions

An app or agent controls an in-process session over a local WebSocket and reads the resulting engine events.

## Sub-features

- `local-upgrade` authorizes the socket upgrade.
- `session-commands` applies JSON commands and broadcasts sequenced engine events.
- `client-shutdown` closes the transport at the host's request.

## How a user gets there

- Start an `EngineServer` in the host, connect to its URL and send `turn.start` or `turn.stop`.
- Send `speak` or `speak.cancel` to the same session, including during a live turn. The host must
  assemble `EngineModules.tts` and `EngineModules.audioOutput`. Without either one, `speak` reports
  `capability.missing`.
- Use `EngineServer(session:)` with the Swift reference session or inject a `SessionEndpoint`
  with `EngineServer(endpoint:)`. `RustSession` conforms to `SessionEndpoint`, so the socket
  probe passes it to `EngineServer(endpoint:)` directly.
- Use the bearer token during the upgrade when the host configures one. Stop the server through its host.

## Where it lives

- [EngineServer](../../Sources/VikyEngineServer/EngineServer.swift) owns the listener and session subscription.
- [SessionEndpoint](../../Sources/VikyEngineCore/Session/SessionEndpoint.swift) defines the host contract.
- [ClientConnection](../../Sources/VikyEngineServer/ClientConnection.swift) handles WebSocket commands and connection errors.
- [Envelope](../../Sources/VikyEngineCore/Events/Envelope.swift) defines the transport frames.
- [RustSession](../../Bindings/Swift/Sources/VikyRustCore/RustSession.swift) runs turns and relays speech
  from its own `RustSpeechSession` into the same event stream.

## How to prove it

Use the [loopback test setup](../../test/TESTING.md).

- Run `swift test --filter 'EngineServerTests|SessionEndpointTests|EnvelopeTests'`. Check the synthetic
  transcript, ordered v1 frames, upgrade authorization, usability after a malformed command and
  the endpoint's lifetime.
- After [building the Swift bridge](../../test/TESTING.md#rust-engine-and-swift-bridge), run
  `swift run --package-path Bindings/Swift --explicit-target-dependency-import-check error VikyProbe socket`
  from the Engine root to exercise the Rust-backed endpoint with synthetic PCM. Check the `wire=` turn
  trace and the `wireSpeech=` trace of interrupted, queued, cancelled and finished speech over a live turn.
- Run the bridge suite `MixedSessionTests` to compare speech and capture on `RustSession` with the
  Swift reference session.
- Keep each command's log as proof.

Automated checks live in the [loopback client suite](../../Tests/VikyEngineServerTests/EngineServerTests.swift),
[endpoint suite](../../Tests/VikyEngineServerTests/SessionEndpointTests.swift),
[literal wire fixtures](../../Tests/VikyEngineCoreTests/EnvelopeTests.swift) and
[Rust endpoint probe](../../Bindings/Swift/Sources/VikyProbe/Cases/Socket.swift).

## Gotchas

- A client receives only events emitted while it is subscribed. Stop the server and the session separately.
- The client fixture reaches the real loopback transport with an in-process session and synthetic input. Hosted services and external clients stay outside this run.
