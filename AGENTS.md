# Viky Engine

Delivery: direct to main.

## North star

Give voice app developers reusable capture, transcription and speech modules with stable contracts.
Keep Core portable and let clients choose their providers and transports independently.

## Work here

- Start with the [feature map](docs/features/README.md) to find the entry point and proof for a user-facing change.
- Use [test/TESTING.md](test/TESTING.md) for the check commands, prerequisites and isolation boundaries.
- Keep the consumer-facing package products independent. The [manifest](Package.swift) declares the graph and the [layout check](scripts/check-package-layout.py) pins it.
- Keep all Apple adapter targets nonisolated by default and mark realtime callbacks explicitly `@Sendable`. Audio taps, converter blocks and synthesizer callbacks run on native queues and can trap if they inherit `MainActor`. The [layout check](scripts/check-package-layout.py) rejects default actor isolation.
- The shared Rust engine lives in `rust/`. Its Swift package in `Bindings/Swift` links a generated, untracked XCFramework. Run `bash scripts/build-rust-bridge.sh` before any Swift command in that package. It rebuilds only a missing or stale artifact, and `make check` runs it before the Swift consumers.
- [README.md](README.md) is the public integration guide. The dated plans and specs are design records.
