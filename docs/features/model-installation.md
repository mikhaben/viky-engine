# Local model installation

A consumer installs or removes a local model and can verify the files before opening the model.

## Sub-features

- `install-model` routes downloads, progress and cancellation through a provisioner.
- `verify-model` checks the installed receipt and files.
- `use-model` holds a lease across inference or cloning.
- `remove-model` removes files or evicts a model after active use has ended.

## How a user gets there

- In a Rust-backed Swift host, build a `ManagedModel` around the native provisioner and use a
  shared `RustModelCoordinator`. Consume `install(_:)` progress and check `isInstalled(_:)`.
  Hold `acquire(_:)` or `withModel(_:_:)` across use, including PocketTTS synthesis and cloning.
  Call `unload(_:evict:)` to evict a loaded model or `remove(_:)` to remove its files.
- A standalone native consumer can call `ModelProvisioner.install(model:)`,
  `isInstalled(model:)` and `remove(model:)` directly.
- TinyASR consumers choose a pack from `TinyASRPack.catalog` and install its ID through
  `TinyASRProvisioner`. Pass the same pack and its directory to `TinyASRSTTEngine`.
  The first pack covers English, Russian and Ukrainian. Each installation contains the
  selected pack and the two small files it needs for speech and language detection.
- Check [CohereNanoProvisioner.isSupported](../../Sources/VikyEngineAppleCohereMetalSTT/CohereNanoProvisioner.swift)
  before offering Nano. Pass the same directory to its provisioner and recognizer.
  The original Cohere adapter uses a separate Core ML model.

## Where it lives

- [ModelProvisioning](../../Sources/VikyEngineAppleSupport/ModelProvisioning.swift) owns provisioning and receipt contracts.
- [RustModelCoordinator](../../Bindings/Swift/Sources/VikyRustCore/ModelsCoordinator.swift) shares
  transfers and tracks leases, eviction and removal through [viky-models](../../rust/crates/viky-models/src/lib.rs).
- [GGUFModelProvisioner](../../Sources/VikyEngineAppleSupport/GGUFModelProvisioner.swift) verifies the allowlisted artifact before publishing it.
- [TinyASRProvisioner](../../Sources/VikyEngineAppleSupport/TinyASRProvisioner.swift) verifies
  the pinned downloads and publishes the pack together.
- [KokoroProvisioner](../../Sources/VikyEngineAppleFluidTTS/KokoroProvisioner.swift) owns the model and G2P roots.
- [PocketTTSModelCache](../../Sources/VikyEngineAppleFluidTTS/PocketTTSModelCache.swift) owns the native
  manager shared by cloning and speech.

## How to prove it

Use the [temporary-root and loopback setup](../../test/TESTING.md) and
[bridge commands](../../test/TESTING.md#rust-engine-and-swift-bridge).

- Run `swift test --filter 'GGUFLoopbackTransferTests|STTModelAccessTests|ProvisionerTests'`. A valid transfer is eventually readable with a receipt. A truncated, invalid or cancelled transfer leaves no installation. A claimed native directory refuses removal.
- Run bridge `ModelsTests` and `VikyProbe models`. Confirm that concurrent callers share an install,
  removal waits for a cancelled writer to drain, and a live lease blocks eviction and removal.
  An unfinished install fails acquisition with `model-install-unfinished`.
- Keep the Swift Testing and probe logs as proof.

Automated: [transfer and receipts](../../Tests/VikyEngineAppleTests/GGUFModelProvisionerTests.swift) and [native claims](../../Tests/VikyEngineAppleTests/STTModelAccessTests.swift).

## Gotchas

- Use an injected temporary G2P root in tests. Production Kokoro and other FluidAudio clients share the real cache.
- Use the model's own directory for `ManagedModel.directory` and the provisioner's receipt root
  for `receiptRoot`. WhisperKit supplies its resolved model path as `receiptID`. Using a parent
  cache directory as the model directory can block unrelated operations there.
- The standalone Rust CLI's optional `local` fixture opens preinstalled files. Its
  [runtime and checksum requirements](../../rust/crates/viky-local/README.md) are independent of
  the Apple model receipts.
