// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VikyRustConsumers",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "viky-engine", path: "../../.."),
        .package(name: "VikyRust", path: "../../../Bindings/Swift"),
    ],
    targets: [
        .executableTarget(
            name: "RecognitionConsumer",
            dependencies: [
                .product(name: "VikyEngineCore", package: "viky-engine"),
                .product(name: "VikyEngineAppleAudio", package: "viky-engine"),
                .product(name: "VikyEngineAppleFluidSTT", package: "viky-engine"),
                .product(name: "VikyRustCore", package: "VikyRust"),
                .product(name: "VikyRustRecognition", package: "VikyRust"),
            ]
        ),
        .executableTarget(
            name: "TinyASRConsumer",
            dependencies: [
                .product(name: "VikyEngineCore", package: "viky-engine"),
                .product(name: "VikyEngineAppleSupport", package: "viky-engine"),
                .product(name: "VikyRustTinyASR", package: "VikyRust"),
            ]
        ),
        .executableTarget(
            name: "SpeechConsumer",
            dependencies: [
                .product(name: "VikyEngineCore", package: "viky-engine"),
                .product(name: "VikyEngineAppleSystemTTS", package: "viky-engine"),
                .product(name: "VikyRustCore", package: "VikyRust"),
            ]
        ),
        .executableTarget(
            name: "MeetingConsumer",
            dependencies: [
                .product(name: "VikyEngineCore", package: "viky-engine"),
                .product(name: "VikyEngineAppleMeeting", package: "viky-engine"),
                .product(name: "VikyRustCore", package: "VikyRust"),
                .product(name: "VikyRustAppleMeeting", package: "VikyRust"),
            ]
        ),
        .executableTarget(
            name: "FullConsumer",
            dependencies: [
                .product(name: "VikyEngineCore", package: "viky-engine"),
                .product(name: "VikyRust", package: "VikyRust"),
            ]
        ),
    ]
)
