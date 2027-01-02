# Dictation and speech

Apps assemble an engine session to transcribe a turn or play a speech request.

## Sub-features

- `dictation-turn` captures and transcribes, or retains audio for a capture-only turn.
- `input-lease` coordinates manual and voice-activated capture on a shared microphone.
- `recognition-route` transcribes through a local model, upload provider or realtime connection.
- `speech-request` synthesizes and plays speech, with queue, interrupt and cancel controls.

## How a user gets there

- Subscribe to `RustSession` or the Swift reference `EngineSession`, then send `turn.start`,
  `turn.stop` or `turn.cancel`. Use `transcribe: false` for capture-only and read retained samples
  for the matching terminal with `takeAudio(for:)`.
- Pass a `LeasedAudioInput` to each manual take. For voice activation, arm `SpeechMonitor` and give
  each started edge's `SpeechUtterance` to the turn that owns it. Stopping that utterance returns
  the monitor to listening. Disarm to close the monitor's capture.
- Inject a recognition adapter through `EngineModules` or call `transcribe` directly. The Rust-backed
  Swift adapters implement Core's `STTEngine` contract.
- Deliver text with [Paster](../../Sources/VikyEngineAppleDesktop/Paster.swift) from `VikyEngineAppleDesktop`.
  `deliver` writes the clipboard, pastes into the app in front or the one the take started in, and can put the old
  clipboard back. [pasteExisting](../../Sources/VikyEngineAppleDesktop/TargetedPaste.swift) sends only the paste keys to
  one process and never touches the clipboard. `swift test --filter VikyEngineAppleDesktopTests` covers both on a
  private pasteboard.
- Send `speak` or `speak.cancel` to a `RustSession` or `EngineSession` that has both a TTS engine and
  an audio output. Speech can run during a turn. For a per-request adapter and a ticket, call
  `RustSpeechSession.speak(_:using:mode:)`. TTS adapters can also provide PCM directly.

## Where it lives

- [RustSession](../../Bindings/Swift/Sources/VikyRustCore/RustSession.swift) runs the turn effects
  from [viky-core](../../rust/crates/viky-core/src/lib.rs) against supplied Swift modules.
  It relays speech from its own `RustSpeechSession` into the same events.
  [SessionActivity](../../Bindings/Swift/Sources/VikyRustCore/SessionActivity.swift) combines both into
  one session state, where speaking wins until it ends.
  [EngineSession](../../Sources/VikyEngineCore/Session/EngineSession.swift) drives the Swift reference
  [TurnMachine](../../Sources/VikyEngineCore/Session/TurnMachine.swift).
- [AppleAudioInput](../../Sources/VikyEngineAppleAudio/AppleAudioInput.swift) opens and owns the capture graph.
  Timestamped dictation opens an input-only [capture session](../../Sources/VikyEngineAppleAudio/DirectAudioInput.swift)
  when System Default or the selected pin resolves to a physical built-in mic. For manual Bluetooth dictation,
  `AppleAudioInput(prefersDirectBluetooth:)` lets a caller opt in only for the UID of an already held physical
  Bluetooth microphone. The engine independently verifies the selected input and trims audio captured before
  the timestamped open request at the capture rate, before conversion. Supply a synchronous, thread-safe
  preference and keep it false outside manual takes. A missing pin's default replacement uses the engine path.
  A direct default follows changes through a Core Audio listener,
  including while silent. An open without that listener fails. Legacy dictation uses this capture
  session for an explicit built-in mic when Bluetooth is the macOS default input.
  The optional `start(filter:)` runs on the serial capture callback before buffering. The filter
  receives the converted chunk and its start in host clock ticks, or zero when unavailable.
  Return a trimmed chunk or nil to exclude audio. Keep the callback short and synchronous.
  Filtering preserves the input sample clock across gaps and lasts only for this capture.
- [startTimestamped](../../Sources/VikyEngineAppleAudio/TimestampedInput.swift) delivers bounded packets
  that carry the device UID, graph epoch, sample position and capture time. It uses the same direct or
  engine capture as dictation. A direct capture failure reaches the reader after the audio accepted before
  it. Stopping during a retry after a failed timestamped replacement reports the handoff failure.
  [BuiltInMicrophone](../../Sources/VikyEngineAppleAudio/BuiltInMicrophone.swift) treats a MacBook's own microphone
  as unplugged while the lid is closed, because macOS cuts it off in hardware but keeps listing it. A capture that
  would use it takes the first other wired microphone instead, and fails with `input-lid-closed` when there is none.
  Phones, Bluetooth headsets, aggregates and virtual devices are never picked this way: they can be asleep, silent
  or change how the headset plays. Closing the lid emits `deviceLost`, opening it `devicesChanged`.
  Starting on the system default because the pinned mic is missing emits `deviceLost`. Dropping or
  cancelling the packet stream closes its capture across graph changes. Call `stop()` to drain verified
  audio and close the capture.
  For an engine capture, [InputUnitBinding](../../Sources/VikyEngineAppleAudio/InputUnitBinding.swift)
  checks the microphone before and after the engine starts. Audio captured during an open or rebuild
  counts toward the packet capacity and becomes readable when the verified graph is published.
  The packet reader rechecks the running unit before delivery, even before a device notification.
  Stop validates the queued tail before closing the unit and drains it only if the binding still matches.
  For timestamped dictation without voice processing, AVAudioEngine requests up to 100 ms of input
  per callback, capped at 4,096 frames. The framework chooses the actual callback size.
  System Default usually runs on a macOS aggregate. To represent a physical mic, the running aggregate
  must have no taps and exactly one input, the authorized microphone. If the default aggregate cannot
  be verified at open, capture pins the authorized mic and listens for default changes. If that listener
  cannot start, capture fails with `input-device-changed`.
  The system aggregate uses its normal capture path even when its microphone is Bluetooth.
  A directly bound Bluetooth unit uses voice processing. Its microphone is `CurrentDevice`
  element 1. Element 0 is its output device.
- [LeasedAudioInput](../../Bindings/Swift/Sources/VikyRustCore/InputLease.swift) and
  [SpeechMonitor](../../Bindings/Swift/Sources/VikyRustCore/AudioActivation.swift) feed timestamped
  packets into [viky-audio](../../rust/crates/viky-audio/src/lib.rs) for lease, pause and activation decisions.
  Only the capture that holds the lease observes the source's device events. The
  [CoreAudio callback](../../Sources/VikyEngineAppleAudio/DeviceEventRegistration.swift) picks the take
  or utterance that owns the microphone before it looks up devices. A
  [relay](../../Bindings/Swift/Sources/VikyRustCore/DeviceEventRelay.swift) then passes the event to that
  owner, or drops it if the owner has finished.
- [MicrophoneCatalog](../../Sources/VikyEngineAppleAudio/MicrophoneCatalog.swift) resolves a saved microphone, then
  one of the same model, then the system default. [RecordingMicrophoneCache](../../Sources/VikyEngineAppleAudio/RecordingMicrophoneCache.swift)
  lists microphones off the main thread and drops a scan that a newer one overtook.
  [CaptureDeviceObserver](../../Sources/VikyEngineAppleAudio/CaptureDeviceObserver.swift) reports a lost microphone to
  whoever owned it when it was lost. [MicrophoneAuthorization](../../Sources/VikyEngineAppleAudio/MicrophoneAuthorization.swift)
  reads the permission without prompting, and asks only through `request()`.
- [BluetoothMicHold](../../Sources/VikyEngineAppleAudio/BluetoothMicHold.swift) keeps a Bluetooth microphone open between
  takes. It starts only when the app arms it. [CaptureCueRoute](../../Sources/VikyEngineAppleAudio/CaptureCueRoute.swift)
  tells the app whether a start sound would play over Bluetooth.
- [CaptureRuntime](../../Bindings/Swift/Sources/VikyRustCore/CaptureRuntime.swift) gives takes and monitors one shared
  microphone. `OpenCapture` is a session whose events are already subscribed. `MicrophoneHandoff` makes a new take wait
  until earlier ones have opened or closed.
- [ManagedSTT and ManagedTTS](../../Bindings/Swift/Sources/VikyRustCore/ManagedEngines.swift) keep a model installed
  while an engine uses it, including work that outlives a cancel. [ModelUse](../../Bindings/Swift/Sources/VikyRustCore/ModelUse.swift)
  does the same for any other operation.
- For a manual take, `LeasedAudioInput.captureTiming.firstSampleNanoseconds` gives the host time
  of the first accepted sample, including any leading trim. Add the word's start offset in
  nanoseconds to estimate its host time. `maximumObservedOffsetNanoseconds` measures the largest
  absolute difference between packet timestamps and this estimate at the nominal sample rate.
  Compare that value with the precision the app needs. A missing timestamp, clock overflow or
  gap in the sample positions makes the offset unavailable for the rest of the take. In that case
  use audio-relative times. [Capture timing tests](../../Bindings/Swift/Tests/VikyRustTests/CaptureTimingTests.swift)
  cover clipped starts, pause, loss, drift and reset.
- [viky-stt](../../rust/crates/viky-stt/src/lib.rs) owns decisions for the Rust recognition routes.
  A [NativeRecognizer](../../Sources/VikyEngineAppleSTTSupport/NativeRecognizer.swift) runs the Apple
  model decode. Each local provider product supplies its own, such as
  [Parakeet](../../Sources/VikyEngineAppleFluidSTT/ParakeetRecognition.swift). Swift also attaches credentials and executes upload and realtime transport effects.
- [RustSpeechSession](../../Bindings/Swift/Sources/VikyRustCore/RustSpeechSession.swift) runs playback and
  adapter effects from the [viky-tts](../../rust/crates/viky-tts/src/lib.rs) scheduler.
  [FirstRenderObservation](../../Sources/VikyEngineAppleAudio/FirstRenderObservation.swift)
  records the first non-silent frame seen by the Apple output tap.

## How to prove it

Use the [local test prerequisites and bridge commands](../../test/TESTING.md#rust-engine-and-swift-bridge).

- Run `swift test --filter 'EngineSessionLifecycleTests|EngineSessionRemediationTests|synthesisRearmsItsDeadlineAfterEachBuffer'`. Observe a terminal per request, separate synthesis and playback timing, and a synthetic stall only after the current idle budget runs out.
- Run `VikyProbe turn`, `overlap`, `activation` and `pressure`. Check capture-only retention,
  isolated takes and lease handoff, the next speech edge on the same input, and explicit pressure
  failures with the admitted prefix retained.
- Run the bridge suites `RecognitionLocalTests`, `RecognitionCloudTests` and `RecognitionRealtimeTests`.
  Check hint snapshots, stable locks, cancellation and a lost upload response that does not cause
  a second upload. `VikyProbe transcript` also drives an upload over loopback.
- Run `VikyProbe speech`, bridge `SpeechSessionTests` and root `FirstRenderTests`. Check per-request
  routing, queue and cancellation settlement, and first-frame evidence only after a render observation.
- Run the bridge suite `MixedSessionTests`. Check on both sessions that speech and capture overlap
  without disturbing each other, and that a fatal speech failure ends the live turn once.
- Run the bridge suite `SessionReliabilityTests`. Check that a stalled subscriber still receives one
  terminal for the live turn and one for the live speech, in either order.
- Run `swift test --filter 'MicrophoneListTests|BluetoothMicHoldTests'` and the bridge suites `CaptureRuntimeTests`,
  `ManagedEnginesTests` and `RecognitionWordTimingTests`. Check stale scans, loss ownership, idle release, take handoff,
  models kept through a cancel, and word times that stay with their own take.
- Run `swift test --filter DirectInputTests`. Check authorized direct Bluetooth selection and that
  a packet crossing the open request retains its exact post-open native PCM suffix.
- Keep the scenario and Swift Testing logs as proof.

Automated coverage includes [native capture filtering](../../Tests/VikyEngineAppleTests/CaptureTapTests.swift),
[direct input selection](../../Tests/VikyEngineAppleTests/DirectInputTests.swift),
[direct input lifecycle](../../Tests/VikyEngineAppleTests/DirectInputLifecycleTests.swift),
[timestamped startup and rebuild](../../Tests/VikyEngineAppleTests/TimestampedInputTests.swift),
[input unit binding](../../Tests/VikyEngineAppleTests/InputUnitBindingTests.swift),
[the closed lid](../../Tests/VikyEngineAppleTests/BuiltInMicrophoneTests.swift) and
[device listener lifetime](../../Tests/VikyEngineAppleTests/DeviceEventRegistrationTests.swift), plus
[lease lifecycle](../../Bindings/Swift/Tests/VikyRustTests/AudioLeaseTests.swift),
[device event ownership](../../Bindings/Swift/Tests/VikyRustTests/DeviceEventLeaseTests.swift) and
[turn settlement](../../Bindings/Swift/Tests/VikyRustTests/SessionReliabilityTests.swift).

## Gotchas

- Subscribe before sending the command. Events published before subscription are unavailable to that subscriber.
- `SessionBudget.eventsPerSubscriber` limits the unread events of each `RustSession` subscriber. The first
  event over the limit is delivered, then `event-subscriber-overflow`. After that the stream carries only
  the terminal of the live turn and the `speechEnded` of a live request whose `speechStarted` it delivered,
  in the order they happen, and finishes. Later turns and requests are left out. Call `events()` again to
  follow them.
- A source can have only one open capture. Pause applies on the capture clock. Stop drains the
  admitted tail and cancel discards unread audio. Read `captureOutcome` for the reason if input fails.
  Create a new `SpeechMonitor` each time you arm capture.
- A leased input reports device events only while its capture holds the microphone. An idle or refused
  take receives none. Its stream ends when that capture closes.
- In a custom `InputPacketSource`, `observeDevices:` must call the recipient as each event happens, then
  pass the event to the handler it returns. Calling the recipient later can give the event to the next
  utterance. Return a closure that ends observation and waits for deliveries already in progress.
  A source without device events returns `{}`.
- `AppleAudioInput.observeDeviceEvents` calls its recipient and handler synchronously. Keep both short.
  The recipient can run while the input is opening its graph, so it must not call back into the input
  or end the observation. The handler may cancel its own observation, replace it or release the input.
- `observeDeviceEvents` and `deviceEvents()` share one observer slot, so the newest caller replaces the
  previous one. Stopping or releasing the input ends observation, even if capture never started. An
  observer that holds the input strongly prevents that release.
- Once the cancel closure returns, that observer's recipient and handler are not called again. It waits
  for calls already running on other threads, even if a stop, replacement or release ended the
  observation first. It never waits for the handler it is called from. If two handlers cancel each
  other at the same time, one cancel returns while the other handler is still finishing. Do not hold
  a lock that the recipient or handler needs while cancelling.
- `RustLocalSTTEngine` supports live previews for Parakeet and Cohere Transcribe 2 Nano.
  Nano repeatedly decodes the uncommitted audio on Metal. WhisperKit, the original Cohere
  adapter, [TinyASRSTTEngine](../../Bindings/Swift/Sources/VikyRustRecognition/TinyASRSTTEngine.swift)
  and `RustCloudSTTEngine` expect a completed take. TinyASR chooses one language per take
  from the installed pack. `RustRealtimeSTTEngine` handles OpenAI realtime STT.
  `RustCloudSTTEngine(wordTimings:)` returns the provider's word times for a take sent as one upload. It is off by
  default, and a take sent in several parts has none.
  The local and upload routes snapshot hints as the take starts. Supply the route and host credentials
  explicitly. A qualified speech detector can flag suspicious blank results where that route supports it.
- A speech refusal throws from `RustSpeechSession.speak`. A `RustSession` reports it as an event.
  Each accepted ticket has one terminal outcome. The queue limit counts waiting requests. `opened()`
  means output is ready to accept PCM. An absent `firstFrameRendered` means the session has no
  observation. The native tap can report host time when available. It cannot measure when sound
  reaches the listener.
- Closing the lid emits `deviceLost` and moves an open timestamped capture to the replacement microphone. Opening it
  moves a capture on the system default back, as any change of the default does. Without a replacement the capture
  stays open and delivers silence, so end it on `deviceLost` when `resolveInputDevice` throws.
- Device, lid and Bluetooth behavior need a hardware run through a consumer. The local proof uses synthetic audio.
