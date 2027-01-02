// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VikyEngineIndependentProductConsumers",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "viky-engine", path: "../../..")
    ],
    targets: [
        .executableTarget(
            name: "AudioConsumer",
            dependencies: [.product(name: "VikyEngineAppleAudio", package: "viky-engine")]
        ),
        .executableTarget(
            name: "DesktopConsumer",
            dependencies: [.product(name: "VikyEngineAppleDesktop", package: "viky-engine")]
        ),
        .executableTarget(
            name: "SupportConsumer",
            dependencies: [.product(name: "VikyEngineAppleSupport", package: "viky-engine")]
        ),
        .executableTarget(
            name: "STTConsumer",
            dependencies: [.product(name: "VikyEngineAppleSTT", package: "viky-engine")]
        ),
        .executableTarget(
            name: "TTSConsumer",
            dependencies: [.product(name: "VikyEngineAppleTTS", package: "viky-engine")]
        ),
        .executableTarget(
            name: "ServerConsumer",
            dependencies: [.product(name: "VikyEngineServer", package: "viky-engine")]
        ),
        .executableTarget(
            name: "MeetingConsumer",
            dependencies: [
                .product(name: "VikyEngineCore", package: "viky-engine"),
                .product(name: "VikyEngineAppleAudio", package: "viky-engine"),
                .product(name: "VikyEngineAppleSTT", package: "viky-engine"),
                .product(name: "VikyEngineAppleMeeting", package: "viky-engine"),
            ]
        ),
        .executableTarget(
            name: "UmbrellaConsumer",
            dependencies: [.product(name: "VikyEngineApple", package: "viky-engine")]
        ),
    ]
)
