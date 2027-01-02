# viky-engine

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A modular voice engine for audio capture, transcription and speech synthesis. Swift hosts compose
Apple audio and model adapters with the Swift reference session or the Rust-backed routes. Rust
hosts can drive the shared engine directly with their own sources, models and output.

Apps can also send session commands and receive events over a local WebSocket.

## Swift products

**`VikyEngineCore`** supplies the event and command vocabulary and Swift reference engine.
It uses Foundation and has zero package dependencies. `CorePurityTests` and a Linux CI build enforce
the boundary.

- the versioned **event/command vocabulary** — `EngineEvent`, `EngineCommand`, and the `EventFrame`
  / `CommandFrame` envelopes that serialize them;
- **`TurnMachine`** — a pure `(state, input) → (state, [effect])` reducer with no IO, so a whole
  dictation turn replays deterministically in a test;
- **`EngineSession`** — the actor that executes those effects against real modules;
- **module contracts** (`AudioInput`, `AudioOutput`, `STTEngine`, `TTSEngine`, `AECProcessing`) plus a
  Null implementation of each.

**Apple adapters** implement Core's contracts using AVFoundation, Core ML and provider transports.

- `VikyEngineAppleAudio` — `AppleAudioInput`, the microphone list and its changes, microphone permission, and
  the Bluetooth microphone hold;
- `VikyEngineAppleSTT` — local and cloud speech-to-text adapters;
- `VikyEngineAppleTTS` — local, cloud, and system speech synthesis adapters;
- `VikyEngineAppleSupport` — public shared key-verification/HTTP/codec types and package-internal
  infrastructure used by STT and TTS.

`VikyEngineAppleDesktop` is separate from the engine contracts. It pastes text into the app in front or a chosen
app and reads the Accessibility and event-posting permissions. No other product links it, so an app asks for it
by name.

The engine never stores API keys. Each app keeps its own and passes one to the provider it creates.

`VikyEngineAppleSTT` and `VikyEngineAppleTTS` re-export one product per provider family. Import a
family product when the app needs only that family:

| Product | Contents | Links |
| --- | --- | --- |
| `VikyEngineAppleSTTSupport` | `NativeRecognizer`, language support, hints and the bundled warmup clip | Core, AppleSupport |
| `VikyEngineAppleFluidSTT` | Parakeet and Cohere engines, provisioners and `NativeRecognizer.parakeet`/`.cohere` | FluidAudio |
| `VikyEngineAppleCohereMetalSTT` | Cohere Transcribe 2 Nano, its provisioner and `NativeRecognizer.cohereNano` on Apple silicon with macOS 26+ | CohereMetal |
| `VikyEngineAppleWhisperSTT` | WhisperKit engine, provisioner and `NativeRecognizer.whisperKit` | WhisperKit |
| `VikyEngineAppleCloudSTT` | ElevenLabs, xAI, OpenAI-compatible and OpenAI Realtime STT | no model framework |
| `VikyEngineAppleDiarization` | Nemotron and pyannote/WeSpeaker provisioners | FluidAudio |
| `VikyEngineAppleTTSSupport` | `NativeSynthesis`, `TTSVoiceOption` and the shared request stream | Core |
| `VikyEngineAppleSystemTTS` | `AVSpeechTTSEngine` | AVFoundation |
| `VikyEngineAppleCloudTTS` | ElevenLabs, Google, OpenAI, OpenRouter and xAI speech | no model framework |
| `VikyEngineAppleFluidTTS` | Kokoro, Supertonic3 and PocketTTS | FluidAudio |

`VikyEngineApple` remains the all-adapters compatibility umbrella. New consumers should import the
narrowest product they use.

SwiftPM resolves every dependency declared in the package graph, so a narrow consumer still fetches
WhisperKit (`argmax-oss-swift`) and `swift-nio`. Resolution does not link them. A target links only
the modules its products depend on, and `make check-consumers` checks the linked modules of each
fixture executable.

### Meeting capture

`VikyEngineAppleMeeting` provides the Swift reference `MeetingSession` for live or deferred
recording. It keeps microphone and system audio separate, emits source-labelled
previews and timestamped final segments, and writes recovery-safe 16 kHz mono Float32 CAF files
incrementally. The app supplies destination URLs and owns retention or deletion.
Batch-only lanes retain audio without preparing
or transcribing during capture; Stop finalizes their CAFs and decodes bounded 30-second sample
windows through the same path as explicit replay. They require archiving and stop capture on archive
loss, keeping a partial result and its available prefix. Live buffering is explicitly bounded and
replay is pull-based, so a long meeting is not retained as one in-memory sample array. The host
supplies any known speaker profiles and owns display names and persistence. The
[meeting feature map](docs/features/meeting-capture.md) also points to the Rust meeting kernel.

Alongside them, **`VikyEngineServer`** puts a running session on a local WebSocket — the same events,
the same commands, a second transport. It depends on Core and swift-nio and nothing else, so a
library-first consumer never links any of it. See [The socket facade](#the-socket-facade).

## Swift reference quickstart

```swift
import VikyEngineCore
import VikyEngineApple

let session = try EngineSession(
    modules: EngineModules(
        audio: AppleAudioInput(),
        stt: WhisperKitSTTEngine(modelFolder: modelFolder),
        tts: AVSpeechTTSEngine()
    )
)

// Subscribe before sending anything — events emitted before you subscribe are not replayed.
let events = await session.events()

await session.send(.startTurn(origin: .human))
// … the user speaks; `turn.stop` comes from a hotkey or a UI control.
await session.send(.stopTurn)

turn: for await event in events {
    switch event {
    case .turnCompleted(_, let transcript, let timing):
        print(transcript.text, timing.millis[.stt] ?? 0)
        break turn
    case .turnFailed(_, let failure, _):
        print(failure.code, failure.message)
        break turn
    case .turnCancelled:
        break turn
    default:
        break
    }
}
await session.shutdown()
```

### Use one capability directly

`EngineSession` is optional. An app that only needs transcription can depend on `VikyEngineCore` and
`VikyEngineAppleSTT`, construct one adapter, and consume its result stream directly:

```swift
import VikyEngineCore
import VikyEngineAppleSTT

let stt = ElevenLabsSTTEngine(apiKey: apiKey, model: "scribe_v3")
for try await result in stt.transcribe(.samples(samples, sampleRate: 16_000)) {
    if result.state == .final { print(result.text) }
}
```

The same applies to synthesis with only `VikyEngineCore` and `VikyEngineAppleTTS`:

```swift
import VikyEngineCore
import VikyEngineAppleTTS

let tts = AVSpeechTTSEngine()
let request = TTSRequest(id: TTSRequestID(rawValue: "preview"), text: "Hello")
for try await chunk in tts.synthesize(request) {
    print(chunk.samples.count, chunk.sampleRate) // route PCM to your output graph
}
```

Pass an explicit model and obtain credentials outside the module. `ElevenLabsSTTEngine` sends `scribe_v2` when no model is given. Distributed apps should not embed a permanent API key; use each provider's documented ephemeral-token flow when appropriate. The `VikyEngineApple` umbrella preserves ordinary rebuilt-source code using `import VikyEngineApple` and unqualified names, but moved declarations have new defining modules—module-qualified spellings and binary module identity are not compatibility promises.

Every event also has a JSON form — `EventFrame(seq:at:event:)` — which is what the socket facade puts
on the wire. Unknown `type` values decode to `.unknown` rather than throwing, and the `x-` prefix is
reserved for consumers' own extensions.

## The socket facade

`VikyEngineServer` exposes a running session over a local WebSocket. The host supplies the session
and owns its lifecycle.

```swift
import VikyEngineServer

let server = EngineServer(session: session)          // 127.0.0.1, ephemeral port, no token
let port = try await server.start()                  // → the bound port
// … ws://127.0.0.1:<port> …
await server.stop()                                  // never touches the session
```

For a different host session, provide a [`SessionEndpoint`](Sources/VikyEngineCore/Session/SessionEndpoint.swift)
and construct `EngineServer(endpoint:)`. The adapter supplies the session's event stream and
forwards Core commands. `RustSession` conforms directly, as the
[socket probe](Bindings/Swift/Sources/VikyProbe/Cases/Socket.swift) shows. Both initializers use the same v1 frames.
The supplied endpoint determines which capabilities are available. `RustSession` handles recording,
transcription and speech. It reports `capabilityMissing` for `speak` unless both
`EngineModules.tts` and `EngineModules.audioOutput` are assembled.

- **Commands in.** One JSON text frame per command, decoded by `CommandFrame`:
  `{"v":1,"type":"turn.start","origin":"human"}`. Fragmented messages are not reassembled.
- **Events out.** One `EventFrame` per event, stamped by the server: `seq` counts every frame the
  server has produced (from 1) and `at` is milliseconds since it started. Each event is encoded once
  and every client gets the identical bytes.
- **No replay.** A client that connects mid-turn sees the rest of that turn and nothing before it;
  the `seq` it arrives on says how much it missed.
- **Transport errors** are `server.error` frames — `{"v":1,"seq":…,"at":…,"type":"server.error",
  "code":"bad-json"|"unknown-command"|"binary-frame","message":…}` — sent only to the client that
  caused them, numbered from the same sequence space as events, and never fatal to the connection.
- **No audio on the wire.** `pushAudio` is an in-process escape hatch and is deliberately absent from
  the command vocabulary; TTS chunks are not transported either. The host owns the microphone and the
  speaker. Audio transport is its own project — formats, backpressure, and the AEC loop — and the
  dictation contract works end to end without it.
- **Who may connect.** Loopback by default. A remote web `Origin` is refused with 403 before the
  upgrade (a WebSocket handshake is exempt from the same-origin policy, so binding to loopback is not
  by itself a boundary against a web page); `file://`, `null`, and loopback origins are allowed, as is
  a request with no `Origin` at all. Set `Configuration.token` and clients must present
  `Authorization: Bearer <token>` on the upgrade request or get a 401 — again before the upgrade, so
  they never see a frame.
- **Slow consumers are disconnected, not buffered.** Each client's outbound queue is capped
  (1 024 frames by default); the frame that would exceed it closes that client with a reason naming
  the cap. The pump never blocks on anyone.
- **Frame sizes.** Inbound frames are capped by `Configuration.maxCommandFrameBytes` (1 MiB).
  Outbound event frames are sent whole and a long transcript can exceed the 16 KiB default some
  WebSocket libraries decode with — browsers have no such limit, but a native client may need its own
  raised.

## Turn policy

Set the silence floor, minimum and maximum take duration, STT timeout and level throttle through
[`SessionPolicy`](Sources/VikyEngineCore/Session/SessionPolicy.swift).

## Rust-backed Swift routes

Add the [`Bindings/Swift` package](Bindings/Swift/Package.swift) to your Swift host. From the Engine root, run `bash scripts/build-rust-bridge.sh` before invoking SwiftPM
for any consumer of this package. The script prepares the untracked arm64 macOS XCFramework
and reuses it when its fingerprint is current. Creating a Rust-backed session, recognition take,
transcript, arbiter, sample budget or model coordinator against an archive from another bridge
revision fails with `bridge-abi-mismatch`.

Pick the products the host needs:

- `VikyRustCore` holds `RustSession`, capture, input arbitration, `RustSpeechSession`,
  `RustMeetingSession` and `RustModelCoordinator`. It links Core, AppleAudio, AppleSupport and
  AppleTTSSupport, and no STT or TTS provider.
- `VikyRustRecognition` adds `RustLocalSTTEngine`, `RustCloudSTTEngine` and `RustRealtimeSTTEngine`
  over `VikyEngineAppleSTTSupport`. Pair it with the provider family the app runs.
- `VikyRustTinyASR` adds `TinyASRSTTEngine` and the downloadable packs. An optimized app that does not
  import it ships none of the TinyASR engine or its pack list. About 42 KB of installer code stays in
  `VikyEngineAppleSupport`.
- `VikyRustAppleMeeting` adapts the Apple meeting modules for `RustMeetingSession`.
- `VikyRust` re-exports `VikyRustCore`, `VikyRustRecognition` and `VikyRustTinyASR` and keeps the model-based
  initializers. It depends on the full Apple STT and TTS products, including WhisperKit.

A Parakeet dictation host depends on `VikyEngineCore`, `VikyEngineAppleAudio`, `VikyEngineAppleFluidSTT`,
`VikyRustCore` and `VikyRustRecognition`:

```swift
let stt = RustLocalSTTEngine(recognizer: .parakeet(modelsDirectory: modelsDirectory))
let session = try RustSession(modules: EngineModules(audio: input, stt: stt), policy: SessionPolicy())
```

Turn transcripts keep the word timings the recognizer returns. The
[recognition consumer](Tests/PackageFixtures/RustConsumers/Sources/RecognitionConsumer/main.swift)
runs this route on synthetic audio.

- **Dictation and capture.** Inject `EngineModules` with input and optional STT, plus `SessionPolicy`, into
  [`RustSession`](Bindings/Swift/Sources/VikyRustCore/RustSession.swift). Subscribe before sending
  `startTurn`. Use `transcribe: false` for capture-only, check the matching terminal, read permitted
  audio with `takeAudio(for:)`, then call `shutdown()`. Handle `capabilityMissing` before waiting
  for a turn ID.
- **Speech during capture.** Add `tts` and `audioOutput` to those `EngineModules` and send `speak` or
  `cancelSpeech` to the same `RustSession`. For echo-cancelled duplex audio, pass the `input` and
  `output` of one `AppleVoiceProcessingAudio`.
- **Shared microphone.** Use one `InputArbiter` across participating routes and one
  `InputPacketSource` per native capture source. Give each manual take its own `LeasedAudioInput`
  or use `SpeechMonitor` for voice activation. The host still chooses devices and controls when to
  pause, arm or release the microphone. [Input setup and ownership](docs/features/voice-turns.md).
  To align words with video, read `input.captureTiming` after the stream ends. Its first sample
  time uses the host clock. Check the [observed offset](docs/features/voice-turns.md) before
  mapping word times to that clock.
- **Recognition.** Supply a `RustLocalSTTEngine`, `RustCloudSTTEngine` or `RustRealtimeSTTEngine`
  to the session, or consume its `STTEngine` stream directly. Swift performs inference and transport.
  The Rust adapter drives the recognition decisions for the selected route. [Recognition contracts](docs/features/voice-turns.md).
- **Speech on its own.** Give [`RustSpeechSession`](Bindings/Swift/Sources/VikyRustCore/RustSpeechSession.swift)
  an `AudioOutput` and choose a `SpeechAdapter` per request. Await the ticket's `opened()` for
  output readiness and `ended()` for the terminal outcome. `firstFrameRendered` requires an actual
  render observation from `AppleAudioOutput`. [Render semantics](docs/features/voice-turns.md).
- **Meetings.** Give [`RustMeetingSession`](Bindings/Swift/Sources/VikyRustCore/MeetingSession.swift)
  host implementations of capture, per-lane recognition and archives, with optional speaker
  labelling. The `VikyRustAppleMeeting` product adapts `MeetingModules` on macOS.
  [Meeting entry points and transcript ownership](docs/features/meeting-capture.md).
- **Model lifecycle.** Share one [`RustModelCoordinator`](Bindings/Swift/Sources/VikyRustCore/ModelsCoordinator.swift)
  across installs, use, eviction and removal. A `ManagedModel` identifies the native provisioner,
  model directory and receipt location. [Model ownership and leases](docs/features/model-installation.md).

## Native Rust clients

The [Rust guide](rust/README.md) lists which crate to import for TinyASR, a microphone, audio conversion
or the recognition contracts, on macOS and Linux.

Enable the `core` feature on `viky-stt` to [feed recognition results into a session](rust/crates/viky-stt/README.md).
The same feature on `viky-tts` and `viky-meeting` converts failures to and from
`viky_core::EngineFailure`. Each crate builds independently by default. The host supplies
audio, model execution, transport and timers.

## Rust CLI

From `rust/`, run `cargo run --locked -p viky-cli -- turn` for a synthetic capture-only turn.
The [testability contract](test/TESTING.md#rust-engine-and-swift-bridge) lists the other scenarios
and the Swift probe commands. Local Parakeet and Kokoro inference uses the optional CLI `local`
feature and a host-provided native runtime and models. [Local fixture setup](rust/crates/viky-local/README.md).

## Build and verification

See the [testability contract](test/TESTING.md) for the local gate, package consumer build and fixture prerequisites.

## Consumers

Viky Voice's package uses local sibling dependencies. In that layout, keep the Engine checkout
at `../viky-engine` relative to Voice and prepare its bridge before building a Voice checkout that
imports `VikyRust`.

## Local model provisioning

Apple provisioners handle vendor downloads and verify the installed layout using versioned receipts.
They cover WhisperKit, Parakeet, Cohere, Cohere Transcribe 2 Nano and TinyASR for STT, Kokoro, Supertonic3 and PocketTTS for synthesis,
and Nemotron diarization and pyannote/WeSpeaker speaker embeddings for meetings. A Rust-backed Swift
host uses the same native provisioners and adds shared lifecycle coordination through
`RustModelCoordinator`. The [standalone Rust local adapter](rust/crates/viky-local/README.md)
loads assets already present on disk.

## Documentation

- [Feature map](docs/features/README.md) — each capability's entry points, behavior and proofs.
- [Testability contract](test/TESTING.md) — check commands, prerequisites and isolation boundaries.
- [STT warmup clip](docs/stt-resources.md) — what the bundled speech clip does and where it comes from.

## License

Viky Engine is available under the [MIT license](LICENSE). Code adapted from other projects keeps its
notice in [third-party notices](THIRD_PARTY_NOTICES.md). Downloaded models and provider services carry
their own terms.
