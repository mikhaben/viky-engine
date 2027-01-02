// swift-tools-version: 6.2
import Foundation
import PackageDescription

let bridge = "Artifacts/VikyBridge.xcframework"
let bridgeManifest = "\(Context.packageDirectory)/\(bridge)/Info.plist"

guard FileManager.default.fileExists(atPath: bridgeManifest) else {
    fatalError("Missing \(bridge). Run `bash scripts/build-rust-bridge.sh` from the viky-engine root first.")
}

let strictSwift: [SwiftSetting] = [.treatAllWarnings(as: .error)]
func engine(_ product: String) -> Target.Dependency {
    .product(name: product, package: "viky-engine")
}

let core = engine("VikyEngineCore")
let kernelProducts = [
    core, engine("VikyEngineAppleAudio"), engine("VikyEngineAppleSupport"), engine("VikyEngineAppleTTSSupport"),
]
let recognitionDependencies: [Target.Dependency] = [
    "VikyBridge", "VikyRustCore", core, engine("VikyEngineAppleSupport"), engine("VikyEngineAppleSTTSupport"),
]
let compatibilityProducts = kernelProducts + [engine("VikyEngineAppleSTT"), engine("VikyEngineAppleTTS")]

let package = Package(
    name: "VikyRust",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "VikyRust", targets: ["VikyRust"]),
        .library(name: "VikyRustCore", targets: ["VikyRustCore"]),
        .library(name: "VikyRustRecognition", targets: ["VikyRustRecognition"]),
        .library(name: "VikyRustTinyASR", targets: ["VikyRustTinyASR"]),
        .library(name: "VikyRustAppleMeeting", targets: ["VikyRustAppleMeeting"]),
    ],
    dependencies: [
        .package(name: "viky-engine", path: "../..")
    ],
    targets: [
        .binaryTarget(name: "VikyBridge", path: bridge),
        .target(name: "VikyRustCore", dependencies: ["VikyBridge"] + kernelProducts, swiftSettings: strictSwift),
        .target(name: "VikyRustRecognition", dependencies: recognitionDependencies, swiftSettings: strictSwift),
        .target(
            name: "VikyRustTinyASR",
            dependencies: recognitionDependencies + [engine("VikyEngineAppleTinyASRPacks")],
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyRust",
            dependencies: ["VikyRustCore", "VikyRustRecognition", "VikyRustTinyASR"] + compatibilityProducts,
            swiftSettings: strictSwift
        ),
        .target(
            name: "VikyRustAppleMeeting",
            dependencies: ["VikyRustCore", core, engine("VikyEngineAppleMeeting")],
            swiftSettings: strictSwift
        ),
        .executableTarget(
            name: "VikyProbe",
            dependencies: [
                "VikyRust",
                "VikyRustAppleMeeting",
                .product(name: "VikyEngineAppleMeeting", package: "viky-engine"),
                .product(name: "VikyEngineServer", package: "viky-engine"),
            ] + compatibilityProducts,
            swiftSettings: strictSwift
        ),
        .testTarget(
            name: "VikyRustTests",
            dependencies: [
                "VikyBridge",
                "VikyRust",
                "VikyRustCore",
                "VikyRustRecognition",
                "VikyRustTinyASR",
                "VikyRustAppleMeeting",
                .product(name: "VikyEngineAppleMeeting", package: "viky-engine"),
            ] + compatibilityProducts,
            swiftSettings: strictSwift
        ),
    ]
)
