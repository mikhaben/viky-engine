import Foundation
import Testing

/// `VikyEngineCore` is the portability insurance: a platform-pure core is what lets the engine's
/// core outlive the Apple runners in front of it. Insurance has to be mechanical, so purity is
/// tested here rather than left to reviewer discipline. The other half of the enforcement lives in
/// `.github/workflows/core-linux.yml`, which compiles Core against a dependency-free manifest.
@Suite struct CorePurityTests {

    /// Frameworks Core must never reach for. Each one would bind the engine's vocabulary and state
    /// machine to Apple platforms.
    private static let bannedImportPattern =
        #"^\s*(@\w+\s+)?import\s+(?:\w+\s+)?(AVFoundation|AVFAudio|CoreML|Speech|AppKit|CoreAudio|Accelerate)\b"#

    private static func coreSourceFiles() throws -> [URL] {
        // #filePath → Tests/VikyEngineCoreTests/CorePurityTests.swift
        let repoRoot = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let coreRoot = repoRoot.appending(path: "Sources/VikyEngineCore")

        guard
            let walker = FileManager.default.enumerator(
                at: coreRoot,
                includingPropertiesForKeys: nil
            )
        else {
            throw PurityTestError.unreadableSourceTree(coreRoot.path)
        }
        return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    private enum PurityTestError: Error { case unreadableSourceTree(String) }

    @Test func coreImportsNoPlatformFrameworks() throws {
        let regex = try NSRegularExpression(
            pattern: Self.bannedImportPattern,
            options: [.anchorsMatchLines]
        )
        let files = try Self.coreSourceFiles()

        // Without this the whole test passes vacuously the day someone moves the sources.
        #expect(!files.isEmpty, "found no Swift files under Sources/VikyEngineCore")

        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let matches = regex.matches(in: source, range: NSRange(source.startIndex..., in: source))
            let offenders = matches.compactMap { Range($0.range, in: source).map { String(source[$0]) } }
            #expect(
                offenders.isEmpty,
                "\(file.lastPathComponent) imports a platform framework: \(offenders.joined(separator: ", "))"
            )
        }
    }

    /// Positive control. A purity check that cannot fail is worse than no check at all, so the
    /// pattern is proven against the forms it is meant to catch — and against the Foundation-only
    /// imports it must leave alone.
    @Test func patternMatchesTheImportFormsItClaimsToCatch() throws {
        let regex = try NSRegularExpression(
            pattern: Self.bannedImportPattern,
            options: [.anchorsMatchLines]
        )
        func matches(_ source: String) -> Bool {
            regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) != nil
        }

        #expect(matches("import AVFoundation"))
        #expect(matches("    import CoreML"))
        #expect(matches("@preconcurrency import AVFAudio"))
        #expect(matches("import class AppKit.NSView"))
        #expect(matches("import AVFoundation.AVAudioEngine"))
        #expect(matches("import Foundation\nimport Accelerate\n"))

        #expect(!matches("import Foundation"))
        #expect(!matches("// import AVFoundation"))
        #expect(!matches("import CoreMLShim"))
    }
}
