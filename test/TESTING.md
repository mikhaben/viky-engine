# Viky Engine testability contract

See the [feature map](../docs/features/README.md) for user entry points and proofs.
See the [Rust migration compatibility checklist](RUST-PARITY.md) for the v1 contracts and pending parity cases.

## Unit and package gate

Run from the worktree root on arm64 macOS with Xcode 27 (Swift 6.4) or newer, Make, Python 3, SwiftLint, Ruff, actionlint, ShellCheck and a rustup-managed Rust toolchain with rustfmt, clippy and the `aarch64-apple-darwin` target. Run `swift --version` and `make package-layout` first when diagnosing a toolchain or manifest failure. The layout check uses SwiftPM's resolved graph, so a fresh worktree may need network access to fetch the checked-in pins and their artifacts. The deployment target is macOS 15.

The full local gate is `heavy -- make check`. `heavy` is the maintainer's limiter for heavy jobs on one machine; without it, drop the prefix. It checks layout and lint, then runs
[`scripts/check-rust-source.py`](../scripts/check-rust-source.py), Rust formatting, clippy, tests
and the configured CLI scenarios through `make rust-check`. The source check fails when a
workspace member does not inherit the workspace lints with `[lints] workspace = true`, or when a
Rust file passes 1000 lines. A frozen legacy file can only shrink, and its limit must follow it
down. Each target of the crates listed in `NO_UNSAFE_CODE`, including integration tests,
must start with `#![forbid(unsafe_code)]`. The same script holds one table of the dependencies each
crate may have. It rejects exact version pins and checks that a TinyASR, daemon or microphone program
links only its own modules.

`make rust-fixtures` runs two programs outside the workspace. The
[daemon fixture](../Tests/PackageFixtures/RustNative/daemon/src/main.rs) uses TinyASR without audio
hardware and pins another `flate2` patch. The
[desktop fixture](../Tests/PackageFixtures/RustNative/desktop/src/main.rs) records from an injected
source and opens no device.

The gate prepares the Rust XCFramework, runs the root Swift tests with strict target imports and builds the standalone
[consumer package](../Tests/PackageFixtures/IndependentProducts/Package.swift). It then builds the
[Rust consumer package](../Tests/PackageFixtures/RustConsumers/Package.swift), and
[`scripts/check-consumer-links.py`](../scripts/check-consumer-links.py) fails when an executable
links a module outside its expected set. The recognition consumer must stay free of WhisperKit,
cloud and TTS providers, and it runs a synthetic take through `RustSession` for a transcript with
word timings. Run `make bridge` before `make check-consumers` on its own. Finally,
`make bridge-test` checks the artifact, tests the bridge package and invokes the configured Swift
probes. `make check-release-links` is separate because it builds the consumers optimized. It fails when
a program that does not use TinyASR ships its native code or pack list. The gate uses synthetic audio and needs no downloaded models. The
[Makefile](../Makefile) owns both scenario lists.

`make package-layout` checks import declarations in library, test and consumer targets against direct target and product edges. A direct product grants the modules exported by its listed targets, including names from resolved binary artifacts. The layout check reads those artifacts across platform slices so Linux also checks imports from Apple-only binaries. SDK and toolchain modules are outside this check. The fixtures in `scripts/test-package-layout.py` exercise direct and transitive source and binary imports, plus SDK imports. The layout and source lint checks use the SwiftParser and SwiftSyntax libraries shipped with the active Swift toolchain. The lint freeze matches exact source lines and occurrence counts by repository-relative path, so it works from a scratch checkout. A baseline record that no longer matches fails the check until it is removed, so the freeze only shrinks. The same holds for the frozen line limits of legacy Swift files over 1000 lines: a limit must follow its file down. Swift tests must not assert on elapsed wall-clock time. The source lint rejects a clock reading inside `#expect` or `#require`, and a variable set from one that an assertion uses within the next 6 lines. Drive time with an injected clock, a latch or a controlled expiry. A probe may print its timing.

Use `swift test --filter 'SuiteOrTestName'` for a named diagnostic. The [manifest](../Package.swift) links each suite to its source target. Suites using system voices stay serialized because the native framework can hang when concurrent requests start together. Keep the opt-in diarization probe disabled unless its model fixture is authorized.

Create a run-specific output directory and keep the command's status. On this Mac `gtimeout` bounds slot admission, compilation and execution.

```sh
engine_check_log_dir=$(mktemp -d)
gtimeout --kill-after=10s 1200s heavy -- make check > "$engine_check_log_dir/check.log" 2>&1
engine_check_status=$?
printf 'exit=%s log=%s\n' "$engine_check_status" "$engine_check_log_dir/check.log"
```

Record the worktree revision, command and log location with the receipt. Before closing a timed-out run, reconcile its managed handle and terminate only its owned children. Preserve its log.

## Targets

### In-process engine

Platform: macOS for Apple adapters, Swift 6.0 Linux for the standalone Core portability job. Driver: Swift Testing with synthetic PCM.

- **Launch and doctor.** Use the named test command from the feature map. Confirm the selected cases actually run and that test output reports the expected target. No separate daemon needs to be started.
- **Fixture.** Use Null modules or injected Apple audio streams for capture. Use scripted transports for realtime STT and injected HTTP senders for provider wire tests. Use temporary archive and model directories, including the Kokoro G2P root.
- **Permissions.** `swift test --filter deniedPermissionReportsAnEngineFact` injects denied and restricted microphone authorization statuses and checks the stable failure code and neutral diagnostic without opening a capture graph.
- **Auth and seed.** No account or real API key is needed. The suites supply fake credentials only where exercising transport headers.
- **Evidence and cleanup.** Retain the Swift Testing log with concrete session, transcript, file and terminal assertions. Tests own their streams and temporary paths. An actual microphone, Bluetooth reconnect, ScreenCaptureKit capture and online model execution require separate authorized evidence.

### Local WebSocket server

Platform: macOS package gate. Driver: Swift Testing with a real ephemeral loopback listener.

- **Launch and doctor.** `swift test --filter 'EngineServerTests|SessionEndpointTests'` starts real ephemeral loopback listeners to exercise the Swift reference session and a scripted `SessionEndpoint`.
- **Auth and seed.** The reference-session fixture uses fake capture and canned transcription. Token tests configure a synthetic credential and use it in the loopback upgrade.
- **Handles.** Commands and events are the [documented WebSocket frames](../README.md#the-socket-facade).
- **Evidence and cleanup.** Preserve the log of received events, upgrade results and transcript assertions. The fixture closes its client, listener and event loop. There is no shared port or externally hosted endpoint.

### Rust engine and Swift bridge

Use Cargo tests and `viky-cli` for the native Rust workspace. Use Swift Testing and `VikyProbe` for
the arm64 macOS binding.

- **Prepare the bridge.** From the Engine root, run `bash scripts/build-rust-bridge.sh` before any
  SwiftPM command that resolves `Bindings/Swift`, including commands issued from a downstream
  package. The script builds `viky-ffi` with `--locked` and stages the XCFramework and fingerprint
  together in `Bindings/Swift/Artifacts`. A stale fingerprint requires a rebuild.
  `make bridge-check` checks freshness without compiling. `--force` rebuilds a current artifact.
  A concurrent build is refused while the build lock is held.
- **Run the bridge suite.** After preparation, use `make bridge-test` or select a suite with
  `swift test --package-path Bindings/Swift --explicit-target-dependency-import-check error --filter '<suite>'`.
  Run one scenario with
  `swift run --package-path Bindings/Swift --explicit-target-dependency-import-check error VikyProbe <name>`.
  The feature map names the synthetic checks for each route.
- **Exercise TinyASR locally.** After preparing the bridge, set `VIKY_TINYASR_MODEL_DIRECTORY`
  to an isolated directory containing the published compressed `en-ru-uk.tzf.gz`,
  `silero_vad.onnx.gz` and `tinylid.bin.gz` from the revision pinned in
  [catalog.json](../rust/crates/viky-tinyasr/catalog.json). Set `VIKY_TINYASR_AUDIO`
  to an isolated, clear 16 kHz mono WAV containing "fox", "dog" and "cloud". Run
  `swift test --package-path Bindings/Swift --explicit-target-dependency-import-check error --filter TinyASRTests`.
  The production provider reads those files offline. The smoke checks automatic and explicit
  English, one final result and native timings.
- **Exercise TinyASR from Rust.** Set `VIKY_TINYASR_MODEL_DIR` to a copy of the same three files and
  `VIKY_TINYASR_AUDIO` to the same speech as 32-bit float mono WAV at 16 kHz. Run
  `cargo test --manifest-path rust/Cargo.toml --release --locked -p viky-tinyasr --test real_model -- --ignored`
  for finished and live takes. With both variables set, `make rust-fixtures` also installs that pack
  through a local transport, transcribes it live and removes it.
- **Check Linux.** `bash scripts/check-linux.sh` runs both fixtures and the workspace tests in Debian
  containers on arm64 and x86_64. Pass `arm64` or `amd64` for one of them. The daemon fixture runs before
  any ALSA package is installed. The source is mounted read-only and the container is removed on exit.
  The two TinyASR variables work here too. It needs Docker and network access for the image and crates.
- **Exercise Cohere Transcribe 2 Nano.** On Apple silicon running macOS 26 or newer, set
  `VIKY_COHERE_NANO_MODEL_DIRECTORY` to an isolated copy of the four files listed in
  [CohereNanoArtifacts](../Sources/VikyEngineAppleCohereMetalSTT/CohereNanoArtifacts.swift)
  and `VIKY_COHERE_NANO_AUDIO` to the same short English WAV described above.
  Run `swift test --filter CohereNanoRealModelTests` at the package root to check automatic
  language selection, vocabulary correction and word times across multiple windows.
- **Run a Rust scenario.** From `rust/`, use `cargo run --locked -p viky-cli -- <name>`.
  The default gate covers `turn`, `audio`, `cloud` and `meeting`. Clippy and tests compile the
  optional `viky-cli/local` feature. The real-inference `local` command needs
  [approved, preseeded fixtures](../rust/crates/viky-local/README.md).
- **Compare turn paths.** Run `compare` explicitly through either driver. The Swift probe pairs
  the reference `EngineSession` with `RustSession`. The CLI exercises the Rust host alone.
  Both check synthetic capture-only, streaming and cancellation traces and emit descriptive timing.
  These runs use scripted recognition and an in-memory delivery sink. They cannot establish
  model accuracy, hardware render timing or delivery into a real app.
- **Measure a full take.** Prepare the bridge, then run the opt-in probe from the Engine root
  with `timeout -k 15s 1200s heavy -- swift run --package-path Bindings/Swift --explicit-target-dependency-import-check error VikyProbe long-take`.
  The probe feeds 7,200 seconds of synthetic 16 kHz mono Float32 through public `RustSession`
  APIs and checks every STT and retained sample and one terminal per turn, through shutdown.
  The batch run checks the complete STT buffer and overlap with a retained take. The streaming
  run holds both recognizers until two jobs have both retention and waiting STT samples charged.
  The short job sends one extra 4,096-frame callback after 56,000 samples.
  The 56,000-sample input queue covers the Voice trial's 1.5-second first-sample timeout plus
  2-second Bluetooth rebuild grace. Session bursts fit 13 full callbacks into that queue and wait
  for sample admission before sending again. Two distinct synthetic leased inputs also exercise
  the separate 224,000-sample shared input budget. Record the charged sample peaks, sample budget
  release after session teardown and the probe process peak RSS in bytes. RSS includes allocator
  overhead. Both STT modes use a script and all audio is generated in-process.
- **CI.** The [Rust engine workflow](../.github/workflows/rust-engine.yml) runs on every push and pull request.
  Its Rust matrix covers the whole workspace on arm64 macOS and x86_64 Linux, and the crates without
  TinyASR or the C bridge on x86_64 Windows. The Linux runner also runs
  `python3 scripts/check-rust-source.py` from the repository root. It checks the Core dependency
  graph alongside the synthetic CLI gate. A second Linux job runs `scripts/check-linux.sh` on native
  x86_64 and arm64 runners. The bridge job builds and runs tests and probes on
  arm64 macOS. A separate opt-in self-hosted job uses approved local inference fixtures. The
  workflow uploads per-scenario logs.
- **Evidence and cleanup.** Keep the command logs and exit statuses. The builder removes its
  staging directory on exit and the OS releases its lock. Use a fresh checkout for a cold build.

## Not covered

The [Swift Core Linux workflow](../.github/workflows/core-linux.yml) runs the manifest and import
checks with Swift 6.2 and compiles Core alone with Swift 6.0. Apple adapters and the macOS consumer
fixtures belong to the macOS gate.

No check enforces the comment ban in Rust sources yet. Clippy has no comment lint, and the
standard rule runs through ast-grep, which the gate does not require. The Rust sources currently
contain no comments.
