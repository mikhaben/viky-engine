# Meeting capture and replay

An app starts a meeting with separate microphone and system-audio lanes, then receives previews or transcribes saved audio after Stop.

## Sub-features

- `meeting-live` captures lanes and emits timestamped transcription.
- `meeting-deferred` captures first and decodes archive windows after Stop.
- `meeting-replay` opens existing lane archives and produces a new result.
- `meeting-speakers` labels a lane's windows and matches available embeddings to host-supplied profiles.
- `meeting-enhance` labels saved lane archives after Stop and rejoins turns cut at a window boundary.

## How a user gets there

- For the Swift reference, construct `MeetingSession`, subscribe to events and call `start` with a
  `MeetingStartRequest`. Call `stop` to finalize, `cancel` to interrupt or `replay` with saved lane URLs.
- In `VikyRustCore`, give `RustMeetingSession` a `RustMeetingModules` value with your capture, STT,
  archive and optional labelling adapters. Use the same Core request, event and result types.
  Feed raw segments and labelled windows to `RustMeetingTranscript` for the live merged view.
  Use `MeetingResult.mergingLabelledWindows()` for the settled view.
- On macOS, import `VikyRustAppleMeeting` to reuse the native capture and archive adapters.
  [RustMeetingModules(apple:)](../../Bindings/Swift/Sources/VikyRustAppleMeeting/AppleMeetingModules.swift)
  accepts the same `MeetingSession.Modules` used by the Swift reference.
- To label saved lanes on macOS, call `run` on
  [RustMeetingEnhancer](../../Bindings/Swift/Sources/VikyRustAppleMeeting/RustMeetingEnhancer.swift).
  Call `repairSeams` to rejoin turns in an existing transcript. Both take the arguments of the
  reference `MeetingEnhancer`.
- A Rust host can step `viky_meeting::MeetingSession` with start, stop, cancel or replay inputs,
  fulfill its requested effects and return completions with the matching epoch. The host supplies
  capture, file reads and writes, recognizers and optional diarizer execution. It answers
  `StopCapture` with `CaptureStopped` only after any open still in progress for that source is closed.

## Where it lives

- [MeetingSession](../../Sources/VikyEngineAppleMeeting/MeetingSession.swift) drives capture,
  archives, stop and replay for the Swift reference.
- [MeetingMicrophoneInput](../../Sources/VikyEngineAppleAudio/MeetingMicrophoneInput.swift) supplies
  timestamped microphone packets. [MeetingCaptureOpening](../../Sources/VikyEngineAppleMeeting/MeetingCaptureOpening.swift)
  owns an input from the moment it starts opening. [SystemAudioInput](../../Sources/VikyEngineAppleMeeting/SystemAudioInput.swift)
  chooses the system capture backend.
- [MeetingTypes](../../Sources/VikyEngineCore/Meeting/MeetingTypes.swift) defines the requests,
  timestamped results and speaker profiles.
- [RustMeetingSession](../../Bindings/Swift/Sources/VikyRustCore/MeetingSession.swift) runs the host
  effects from [viky-meeting](../../rust/crates/viky-meeting/src/lib.rs). The
  [NativeDiarization](../../Sources/VikyEngineAppleMeeting/NativeDiarization.swift) seam gives an
  Apple host per-lane scores and optional embeddings.
- [MeetingPassHost](../../Bindings/Swift/Sources/VikyRustCore/MeetingPassHost.swift) runs the requests of
  [OfflineLabelling](../../rust/crates/viky-meeting/src/offline.rs) and
  [SeamRepair](../../rust/crates/viky-meeting/src/seams.rs) one at a time.

## How to prove it

Use the [local test prerequisites](../../test/TESTING.md).

- Run `swift test --filter 'MeetingDeferredSessionTests|MeetingSessionFinalizationTests|MeetingOwnershipRegressionTests|MeetingRecordingSafetyTests|MeetingCaptureOpeningTests|AppleMeetingMicrophoneInputTests|SystemAudioInputTests'`. The fixtures deliver synthetic lane audio and read it back from temporary archives. Verify the transcript or explicit partial result, one terminal event, and refusal of provider output after the deadline.
- From `rust/`, run `cargo run --locked -p viky-cli -- meeting` for dual-lane replay with in-memory
  archives. Check that a short system-lane read produces a partial result with the earlier windows
  and the microphone lane preserved.
- Run `cargo test --locked -p viky-meeting` for labelled-window replacement, known-speaker matching,
  loss of an embedder, replay cancellation and stale completions.
- From the repository root, run `cargo test --manifest-path rust/Cargo.toml --locked -p viky-stt cloud`
  for the synthetic Groq window checks. Verify the wait after a transient 429, the attempt bound,
  and that cancellation during the wait prevents another send.
- After preparing the bridge, run `swift test --package-path Bindings/Swift --filter MeetingCaptureOpeningTests`.
  It holds each input mid-open while the meeting ends and checks that the result waits for the input
  to close, then records a second meeting on the same inputs.
- Run `swift test --filter NativeDiarizationTests` for the native speaker adapter contract with injected backends.
- After preparing the bridge, run `swift run --package-path Bindings/Swift VikyProbe meeting`.
  The [Swift meeting probe](../../Bindings/Swift/Sources/VikyProbe/Cases/Meeting.swift) covers live
  capture, replay, labelled windows, archive loss and cancellation during startup.
- Run the `MeetingEnhancerTests` bridge suite as described in [TESTING](../../test/TESTING.md)
  for saved-lane labelling and seam repair against the Swift reference. It uses synthetic archives
  and a scripted diarizer.
- Keep the scenario and test logs as proof.

Automated coverage includes [deferred capture](../../Tests/VikyEngineAppleTests/MeetingDeferredSessionTests.swift),
[lost lanes and session reuse](../../Tests/VikyEngineAppleTests/MeetingRecordingSafetyTests.swift),
[labelled-window merge](../../rust/crates/viky-meeting/tests/meeting/merge.rs),
[speaker labelling](../../rust/crates/viky-meeting/tests/meeting/labelling.rs) and
[offline passes](../../rust/crates/viky-meeting/tests/meeting/passes.rs).

## Gotchas

- Deferred capture needs archive URLs. The host chooses their location and retention.
- The Rust cloud recognizer applies bounded backoff to a single-request window only when the
  provider refuses it with a retryable HTTP 429. It honors `Retry-After` within the
  [retry policy](../../rust/crates/viky-stt/src/retry.rs) and remains subject to meeting
  cancellation and any configured finalization deadline.
- Losing one capture lane makes the result partial and leaves the other lane recording. In a deferred meeting, a packet with a rejected time counts as losing that lane. Every meeting stops by itself when no lane is left. A microphone that is still opening counts as a lane. A deferred meeting also stops when an archive write fails.
- With the lid closed, a meeting that would record the MacBook's own microphone records another wired one, or loses
  that lane at once with `input-lid-closed`. Closing the lid during a meeting moves the lane to another wired
  microphone, now or when one is plugged in, and it stays there. Without one the lane is silent until the lid opens.
- Stop and Cancel withdraw an input that has not begun opening. They wait for one that is already
  opening, close it and only then report the result. An operating system permission prompt left
  unanswered therefore holds the result back. Allowing access after Stop does not open the microphone.
- System capture rebuilds after each route change. A rebuild that fails before it delivers a packet ends the lane. Once the process tap is found silent, later rebuilds use ScreenCaptureKit.
- System audio packets use acquisition times on the machine uptime clock. ScreenCaptureKit maps
  the stream's presentation timestamps to host time. The process tap uses the input timestamp
  from Core Audio. Both account for audio held across contiguous sample-rate conversion calls.
- In the Rust merge, a labelled window replaces raw text only for its own lane and window. An
  empty labelled window replaces that window with silence. A missing window keeps the raw text.
  Keep the raw transcript and any remembered speaker names in the host.
- Seam repair keeps the original pieces when the archive is short, the decode fails or the decoded
  text is blank. A malformed saved segment stays exactly as saved. No turn is joined across it, and
  other turns are still repaired.
- The Rust CLI uses fixture sources. Real CoreAudio and ScreenCaptureKit capture require separate
  device approval.
