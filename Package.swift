// swift-tools-version: 6.2
import PackageDescription

let strictSwift: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
    name: "viky-engine",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "VikyEngineCore", targets: ["VikyEngineCore"]),
        .library(name: "VikyEngineAppleAudio", targets: ["VikyEngineAppleAudio"]),
        .library(name: "VikyEngineAppleDesktop", targets: ["VikyEngineAppleDesktop"]),
        .library(name: "VikyEngineAppleSupport", targets: ["VikyEngineAppleSupport"]),
        .library(name: "VikyEngineAppleSTT", targets: ["VikyEngineAppleSTT"]),
        .library(name: "VikyEngineAppleSTTSupport", targets: ["VikyEngineAppleSTTSupport"]),
        .library(name: "VikyEngineAppleCloudSTT", targets: ["VikyEngineAppleCloudSTT"]),
        .library(name: "VikyEngineAppleFluidSTT", targets: ["VikyEngineAppleFluidSTT"]),
        .library(name: "VikyEngineAppleCohereMetalSTT", targets: ["VikyEngineAppleCohereMetalSTT"]),
        .library(name: "VikyEngineAppleWhisperSTT", targets: ["VikyEngineAppleWhisperSTT"]),
        .library(name: "VikyEngineAppleTinyASRPacks", targets: ["VikyEngineAppleTinyASRPacks"]),
        .library(name: "VikyEngineAppleTTS", targets: ["VikyEngineAppleTTS"]),
        .library(name: "VikyEngineAppleTTSSupport", targets: ["VikyEngineAppleTTSSupport"]),
        .library(name: "VikyEngineAppleSystemTTS", targets: ["VikyEngineAppleSystemTTS"]),
        .library(name: "VikyEngineAppleCloudTTS", targets: ["VikyEngineAppleCloudTTS"]),
        .library(name: "VikyEngineAppleFluidTTS", targets: ["VikyEngineAppleFluidTTS"]),
        .library(name: "VikyEngineAppleDiarization", targets: ["VikyEngineAppleDiarization"]),
        .library(name: "VikyEngineAppleMeeting", targets: ["VikyEngineAppleMeeting"]),
        .library(name: "VikyEngineApple", targets: ["VikyEngineApple"]),
        .library(name: "VikyEngineServer", targets: ["VikyEngineServer"]),
    ],
    dependencies: [
        // WhisperKit's repo was renamed/merged into argmax-oss-swift; pinned exact (not `from:`) so a
        // future tag can't silently pull in the known-unstable `main`-adjacent regressions. Same pin
        // as viky-voice, so that app's measurements and behavior transfer to this engine unchanged.
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift", exact: "1.1.0"),
        // Parakeet (on-device STT). Fast-moving 0.x where minor bumps break — pinned exact for the
        // same reason as WhisperKit, and to the same version viky-voice ships.
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.17.2"),
        .package(
            url: "https://github.com/BradleyFarquharson/cohere-metal",
            revision: "f48edd5f476d1e65d2cb652f2f1a6458dce51aec"),
        // The socket facade's only dependency. `from:` rather than the exact pins above: swift-nio is
        // a mature 2.x with a strict source-stability record, and the facade uses nothing but its
        // documented server-upgrade path. The floor is the version viky-voice already resolves.
        .package(url: "https://github.com/apple/swift-nio", from: "2.75.0"),
    ],
    targets: [
        // Platform-pure: Foundation only, zero package dependencies. Enforced by CorePurityTests
        // and by .github/workflows/core-linux.yml.
        .target(name: "VikyEngineCore", swiftSettings: strictSwift),
        .target(
            name: "VikyEngineAppleAudio",
            dependencies: ["VikyEngineCore", "VikyEngineAppleSupport"],
            swiftSettings: strictSwift
        ),
        .target(name: "VikyEngineAppleDesktop", swiftSettings: strictSwift),
        .target(
            name: "VikyEngineAppleSupport",
            dependencies: ["VikyEngineCore"],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleFluidSupport",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio")
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleSTTSupport",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleSupport",
            ],
            resources: [.process("Resources")],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleTinyASRPacks",
            dependencies: ["VikyEngineAppleSupport"],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleCloudSTT",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleSupport",
                "VikyEngineAppleSTTSupport",
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleFluidSTT",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleSupport",
                "VikyEngineAppleFluidSupport",
                "VikyEngineAppleSTTSupport",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleCohereMetalSTT",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleSupport",
                "VikyEngineAppleSTTSupport",
                .product(name: "CohereMetal", package: "cohere-metal"),
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleWhisperSTT",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleSupport",
                "VikyEngineAppleSTTSupport",
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleDiarization",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleSupport",
                "VikyEngineAppleFluidSupport",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleSTT",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleSTTSupport",
                "VikyEngineAppleCloudSTT",
                "VikyEngineAppleFluidSTT",
                "VikyEngineAppleCohereMetalSTT",
                "VikyEngineAppleWhisperSTT",
                "VikyEngineAppleDiarization",
                "VikyEngineAppleTinyASRPacks",
            ],
            swiftSettings: strictSwift
        ),
        .target(name: "VikyEngineAppleTTSSupport", dependencies: ["VikyEngineCore"], swiftSettings: strictSwift),
        .target(
            name: "VikyEngineAppleSystemTTS",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleTTSSupport",
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleCloudTTS",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleSupport",
                "VikyEngineAppleTTSSupport",
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleFluidTTS",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleSupport",
                "VikyEngineAppleFluidSupport",
                "VikyEngineAppleTTSSupport",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleTTS",
            dependencies: [
                "VikyEngineAppleSystemTTS",
                "VikyEngineAppleCloudTTS",
                "VikyEngineAppleFluidTTS",
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineAppleMeeting",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineAppleAudio",
                "VikyEngineAppleSupport",
                "VikyEngineAppleFluidSupport",
                "VikyEngineAppleDiarization",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyEngineApple",
            dependencies: [
                "VikyEngineAppleMeeting",
                "VikyEngineAppleAudio",
                "VikyEngineAppleSupport",
                "VikyEngineAppleSTT",
                "VikyEngineAppleTTS",
            ],
            swiftSettings: strictSwift
        ),
        // Foundation + swift-nio only, so the facade is Linux-capable by construction: it links
        // Core, never the Apple runners. A library-first consumer never pulls any of this in.
        .target(
            name: "VikyEngineServer",
            dependencies: [
                "VikyEngineCore",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
            ],
            swiftSettings: strictSwift
        ),
        .testTarget(name: "VikyEngineCoreTests", dependencies: ["VikyEngineCore"], swiftSettings: strictSwift),
        .testTarget(
            name: "VikyEngineAppleDesktopTests", dependencies: ["VikyEngineAppleDesktop"], swiftSettings: strictSwift),
        .testTarget(
            name: "VikyEngineAppleCohereMetalSTTTests",
            dependencies: [
                "VikyEngineAppleCohereMetalSTT", "VikyEngineAppleSTTSupport", "VikyEngineCore",
                "VikyEngineAppleSupport",
            ],
            swiftSettings: strictSwift
        ),
        .testTarget(
            name: "VikyEngineAppleTests",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineApple",
                "VikyEngineAppleAudio",
                "VikyEngineAppleSupport",
                "VikyEngineAppleSTT",
                "VikyEngineAppleSTTSupport",
                "VikyEngineAppleCloudSTT",
                "VikyEngineAppleFluidSTT",
                "VikyEngineAppleWhisperSTT",
                "VikyEngineAppleDiarization",
                "VikyEngineAppleTTS",
                "VikyEngineAppleTTSSupport",
                "VikyEngineAppleSystemTTS",
                "VikyEngineAppleCloudTTS",
                "VikyEngineAppleFluidTTS",
                "VikyEngineAppleMeeting",
                "VikyEngineAppleFluidSupport",
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            swiftSettings: strictSwift
        ),
        .testTarget(
            name: "VikyEngineServerTests",
            dependencies: [
                "VikyEngineCore",
                "VikyEngineServer",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
            ],
            swiftSettings: strictSwift
        ),
    ]
)
