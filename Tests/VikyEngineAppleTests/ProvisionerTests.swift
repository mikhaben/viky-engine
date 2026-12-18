import FluidAudio
import Foundation
import Testing
import VikyEngineAppleFluidSupport
import VikyEngineAppleSTT
import VikyEngineAppleSupport
import VikyEngineAppleTTS
import VikyEngineCore

@Suite("Provisioner recorder seams", .serialized)
struct ProvisionerTests {

    // MARK: - WhisperKit

    @Suite("WhisperKit")
    struct WhisperKitSuite {

        @Test("install-to-isInstalled, two calls recorded (model + tokenizer)")
        func installAgreestoLoader() async throws {
            let base = tempDir()
            let tok = tempDir()
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tok, withIntermediateDirectories: true)

            let captured = Capture()
            let variant = "openai_whisper-small_216MB"
            let repo = "argmaxinc/whisperkit-coreml"
            let recorders = WhisperKitProvisioner.WhisperKitRecorders(
                downloadModel: { v, b, r, emit in
                    captured.append("model|\(v)|\(r)|\(b.path)")
                    let leaf = b.appending(path: "models").appending(path: r).appending(path: v)
                    for n in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
                        try installFile("\(n).mlmodelc", in: leaf)
                    }
                    emit(1.0)
                    return leaf
                },
                downloadTokenizer: { tokenizerRepo, tokenizerBase in
                    captured.append("tokenizer|\(tokenizerRepo)|\(tokenizerBase.path)")
                    try installFile("models/\(tokenizerRepo)/tokenizer.json", in: tokenizerBase)
                }
            )
            let p = WhisperKitProvisioner(downloadBase: base, tokenizerBase: tok, recorders: recorders)

            let progresses = try await drain(p, model: variant)
            #expect(progresses.last?.fraction == 1.0)

            #expect(
                captured.values == [
                    "model|\(variant)|\(repo)|\(base.path)",
                    "tokenizer|openai/whisper-small|\(tok.path)",
                ])
            #expect(await p.isInstalled(model: variant) == true)

            let receipt = ModelInstallCoordinator.receiptURL(
                family: p.family, model: p.modelDirectory(for: variant).standardizedFileURL.path,
                primaryRoot: base)
            #expect(FileManager.default.fileExists(atPath: receipt.path))
            removeTree(base)
            removeTree(tok)
        }

        @Test("leaf-mismatch returned by vendor is rejected")
        func leafMismatchRejected() async throws {
            let base = tempDir()
            let tok = tempDir()
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tok, withIntermediateDirectories: true)

            let recorders = WhisperKitProvisioner.WhisperKitRecorders(
                downloadModel: { _, b, _, _ in b.appending(path: "wrong-leaf") },
                downloadTokenizer: { _, _ in }
            )
            let p = WhisperKitProvisioner(downloadBase: base, tokenizerBase: tok, recorders: recorders)

            var err: Error?
            do { _ = try await drain(p, model: "openai_whisper-small_216MB") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-download-failed")
            #expect(failure.message.contains("expected"))

            let receipt = ModelInstallCoordinator.receiptURL(
                family: p.family, model: "openai_whisper-small_216MB", primaryRoot: base)
            #expect(FileManager.default.fileExists(atPath: receipt.path) == false)
            removeTree(base)
            removeTree(tok)
        }

        @Test("torn layout (missing coremldata.bin) rejected pre-receipt")
        func tornLayoutRejected() async throws {
            let base = tempDir()
            let tok = tempDir()
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tok, withIntermediateDirectories: true)

            let recorders = WhisperKitProvisioner.WhisperKitRecorders(
                downloadModel: { v, b, _, _ in
                    let leaf = b.appending(path: "models").appending(path: "argmaxinc/whisperkit-coreml").appending(
                        path: v)
                    // Two full bundles, one truncated (no coremldata.bin).
                    try installFile("AudioEncoder.mlmodelc", in: leaf)
                    try installFile("TextDecoder.mlmodelc", in: leaf)
                    try FileManager.default.createDirectory(
                        at: leaf.appending(path: "MelSpectrogram.mlmodelc"),
                        withIntermediateDirectories: true)
                    return leaf
                },
                downloadTokenizer: { _, b in
                    try installFile("models/openai/whisper-small/tokenizer.json", in: b)
                }
            )
            let p = WhisperKitProvisioner(downloadBase: base, tokenizerBase: tok, recorders: recorders)

            var err: Error?
            do { _ = try await drain(p, model: "openai_whisper-small_216MB") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-corrupt")
            removeTree(base)
            removeTree(tok)
        }

        @Test("post-receipt tokenizer mutation flips isInstalled to false")
        func postReceiptMutationDetected() async throws {
            let base = tempDir()
            let tok = tempDir()
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tok, withIntermediateDirectories: true)

            let recorders = WhisperKitProvisioner.WhisperKitRecorders(
                downloadModel: { v, b, _, _ in
                    let leaf = b.appending(path: "models").appending(path: "argmaxinc/whisperkit-coreml").appending(
                        path: v)
                    for n in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
                        try installFile("\(n).mlmodelc", in: leaf)
                    }
                    return leaf
                },
                downloadTokenizer: { _, b in
                    try installFile("models/openai/whisper-small/tokenizer.json", in: b)
                }
            )
            let p = WhisperKitProvisioner(downloadBase: base, tokenizerBase: tok, recorders: recorders)
            _ = try await drain(p, model: "openai_whisper-small_216MB")
            #expect(await p.isInstalled(model: "openai_whisper-small_216MB") == true)

            // Mutate the tokenizer file (change size).
            let tokFile = tok.appending(path: "models/openai/whisper-small/tokenizer.json")
            try Data("{\"mutated\":true}".utf8).write(to: tokFile, options: .atomic)
            #expect(await p.isInstalled(model: "openai_whisper-small_216MB") == false)
            removeTree(base)
            removeTree(tok)
        }

        @Test("remove clears the variant leaf + receipt, keeps the cache root")
        func removeCleansUp() async throws {
            let base = tempDir()
            let tok = tempDir()
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tok, withIntermediateDirectories: true)

            let recorders = WhisperKitProvisioner.WhisperKitRecorders(
                downloadModel: { v, b, _, _ in
                    let leaf = b.appending(path: "models").appending(path: "argmaxinc/whisperkit-coreml").appending(
                        path: v)
                    for n in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
                        try installFile("\(n).mlmodelc", in: leaf)
                    }
                    return leaf
                },
                downloadTokenizer: { _, b in
                    try installFile("models/openai/whisper-small/tokenizer.json", in: b)
                }
            )
            let p = WhisperKitProvisioner(downloadBase: base, tokenizerBase: tok, recorders: recorders)
            _ = try await drain(p, model: "openai_whisper-small_216MB")

            let leaf = p.modelDirectory(for: "openai_whisper-small_216MB")
            #expect(FileManager.default.fileExists(atPath: leaf.path))
            try await p.remove(model: "openai_whisper-small_216MB")
            #expect(FileManager.default.fileExists(atPath: leaf.path) == false)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(await p.isInstalled(model: "openai_whisper-small_216MB") == false)
            removeTree(base)
            removeTree(tok)
        }

        @Test("invalid model ids cannot remove sibling or parent paths")
        func invalidRemoveDoesNotDeleteAnything() async throws {
            let base = tempDir()
            let tok = tempDir()
            let sentinel = base.deletingLastPathComponent().appending(
                path: "viky-whisper-sentinel-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tok, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: sentinel)
            let p = WhisperKitProvisioner(downloadBase: base, tokenizerBase: tok)

            for model in ["", "|", "../..|x"] {
                var error: Error?
                do { try await p.remove(model: model) } catch let caught { error = caught }
                let failure = try #require(error as? EngineFailure)
                #expect(failure.code == "model-unknown")
            }
            #expect(FileManager.default.fileExists(atPath: sentinel.path))
            try? FileManager.default.removeItem(at: sentinel)
            removeTree(base)
            removeTree(tok)
        }

        @Test("cancellation between sub-ops leaves no receipt")
        func cancellationLeavesNoReceipt() async throws {
            let base = tempDir()
            let tok = tempDir()
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tok, withIntermediateDirectories: true)

            let recorders = WhisperKitProvisioner.WhisperKitRecorders(
                downloadModel: { v, b, _, _ in
                    let leaf = b.appending(path: "models").appending(path: "argmaxinc/whisperkit-coreml").appending(
                        path: v)
                    for n in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
                        try installFile("\(n).mlmodelc", in: leaf)
                    }
                    return leaf
                },
                downloadTokenizer: { _, _ in throw CancellationError() }
            )
            let p = WhisperKitProvisioner(downloadBase: base, tokenizerBase: tok, recorders: recorders)

            var err: Error?
            do { _ = try await drain(p, model: "openai_whisper-small_216MB") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-download-cancelled")

            let receipt = ModelInstallCoordinator.receiptURL(
                family: p.family, model: "openai_whisper-small_216MB", primaryRoot: base)
            #expect(FileManager.default.fileExists(atPath: receipt.path) == false)
            removeTree(base)
            removeTree(tok)
        }

        @Test("custom repo accepted without byte budget (no pre-flight)")
        func customRepoAccepted() async {
            let base = tempDir()
            let tok = tempDir()
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: tok, withIntermediateDirectories: true)

            let p = WhisperKitProvisioner(downloadBase: base, tokenizerBase: tok)
            // Custom repo+variant → nil budget → preflight skipped (0 returned).
            let bytes = try? await p.requiredBytes(model: "myorg/whisper-x|custom-variant")
            #expect(bytes == 0)
            // Unknown to the curated set: not installed (nothing was written).
            #expect(await p.isInstalled(model: "myorg/whisper-x|custom-variant") == false)
            removeTree(base)
            removeTree(tok)
        }
    }

    // MARK: - Parakeet

    @Suite("Parakeet")
    struct ParakeetSuite {

        @Test("install pins to= and encoderPrecision=.int8, isInstalled agrees")
        func installPinsArgs() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

            let captured = Capture()
            let target = ParakeetModelCache.resolvedModelDirectory(for: root)
            let recorders = ParakeetProvisioner.ParakeetRecorders(
                download: { to, precision, emit in
                    captured.append("to=\(to.path)|precision=\(precision)")
                    let required = ModelNames.ASR.requiredModelsV3(precision: .int8)
                        .union([ModelNames.ASR.vocabulary(for: .parakeetV3)])
                    for name in required {
                        try installFile(name, in: to)
                    }
                    emit(1.0)
                    return to
                }
            )
            let p = ParakeetProvisioner(modelsDirectory: root, recorders: recorders)

            #expect(try await p.requiredBytes(model: "v3") == 483_256_769)
            _ = try await drain(p, model: "v3")

            #expect(captured.values == ["to=\(target.path)|precision=int8"])
            #expect(await p.isInstalled(model: "v3") == true)
            removeTree(root)
        }

        @Test("unknown model id rejected before any download")
        func unknownIdRejected() async throws {
            let root = tempDir()
            let recorders = ParakeetProvisioner.ParakeetRecorders(
                download: { _, _, _ in URL(fileURLWithPath: "/dev/null") }
            )
            let p = ParakeetProvisioner(modelsDirectory: root, recorders: recorders)
            var err: Error?
            do { _ = try await drain(p, model: "v2") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-unknown")
            #expect(failure.message.contains("v2"))
        }

        @Test("remove targets the resolved directory, keeps consumer root")
        func removeKeepsConsumerRoot() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try "marker".write(to: root.appending(path: "consumer.marker"), atomically: true, encoding: .utf8)

            let target = ParakeetModelCache.resolvedModelDirectory(for: root)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try "model".write(
                to: target.appending(path: "preprocessor.mlmodelc"),
                atomically: true, encoding: .utf8)

            let recorders = ParakeetProvisioner.ParakeetRecorders(
                download: { _, _, _ in URL(fileURLWithPath: "/dev/null") }
            )
            let p = ParakeetProvisioner(modelsDirectory: root, recorders: recorders)
            try await p.remove(model: "v3")

            #expect(FileManager.default.fileExists(atPath: target.path) == false)
            #expect(FileManager.default.fileExists(atPath: root.appending(path: "consumer.marker").path))
            #expect(await p.isInstalled(model: "v3") == false)
            removeTree(root)
        }
    }

    // MARK: - Diarizer

    @Suite("Diarizer")
    struct DiarizerSuite {

        @Test("install-to-isInstalled, receipt uses the loader directory")
        func installAgreesToLoader() async throws {
            let root = tempDir()
            let modelDirectory = root.appending(path: Repo.diarizer.folderName)
            let captured = Capture()
            let recorders = DiarizerProvisioner.DiarizerRecorders(
                download: { to, emit in
                    captured.append("to=\(to.path)")
                    for name in ModelNames.Diarizer.requiredModels {
                        try installFile(name, in: to)
                    }
                    try writeRevisionMarker(Repo.diarizer.revision, in: to)
                    emit(0.5)
                    emit(1.0)
                }
            )
            let p = DiarizerProvisioner(modelsDirectory: modelDirectory, recorders: recorders)

            #expect(await p.isInstalled(model: "pyannote") == false)
            let progresses = try await drain(p, model: "pyannote")

            #expect(progresses.count >= 2)
            #expect(progresses.first?.fraction == 0.5)
            #expect(progresses.last?.fraction == 1.0)
            #expect(captured.values == ["to=\(modelDirectory.path)"])
            #expect(await p.isInstalled(model: "pyannote") == true)
            let receipt = ModelInstallCoordinator.receiptURL(
                family: p.family, model: "pyannote", primaryRoot: modelDirectory)
            #expect(FileManager.default.fileExists(atPath: receipt.path))
            removeTree(root)
        }

        @Test("a folder without FluidAudio's revision marker is not installed")
        func pyannoteFolderWithoutRevisionMarkerIsNotInstalled() async throws {
            let root = tempDir()
            let modelDirectory = root.appending(path: Repo.diarizer.folderName)
            let recorders = DiarizerProvisioner.DiarizerRecorders(
                download: { to, emit in
                    for name in ModelNames.Diarizer.requiredModels {
                        try installFile(name, in: to)
                    }
                    emit(1.0)
                }
            )
            let p = DiarizerProvisioner(modelsDirectory: modelDirectory, recorders: recorders)
            _ = try await drain(p, model: "pyannote")

            #expect(await p.isInstalled(model: "pyannote") == false)
            try writeRevisionMarker("0000000000000000000000000000000000000000", in: modelDirectory)
            #expect(await p.isInstalled(model: "pyannote") == false)
            try writeRevisionMarker(Repo.diarizer.revision, in: modelDirectory)
            #expect(await p.isInstalled(model: "pyannote") == true)
            removeTree(root)
        }
    }

    // MARK: - Nemotron diarizer

    @Suite("Nemotron diarizer")
    struct NemotronDiarizerSuite {
        private static let bundle = "monolithic/Nemotron3Diarizer_fast128.mlmodelc"

        private static func recorders(
            captured: Capture, writeSilenceEmbedding: Bool = true
        ) -> NemotronDiarizerProvisioner.NemotronRecorders {
            NemotronDiarizerProvisioner.NemotronRecorders(
                downloadBundle: { repo, emit in
                    captured.append("bundle=\(repo.path)")
                    let bundle = repo.appending(path: bundle)
                    try installFile("coremldata.bin", in: bundle)
                    try installFile("model.mil", in: bundle)
                    try installFile("weights/weight.bin", in: bundle)
                    emit(1.0)
                },
                downloadSilenceEmbedding: { repo in
                    captured.append("sil=\(repo.path)")
                    if writeSilenceEmbedding {
                        try installFile(ModelNames.Nemotron3.silenceEmbeddingFile, in: repo)
                    }
                }
            )
        }

        @Test("install lays out the loader's repo folder, writes the weights marker and a receipt")
        func installRecordsReceiptAndMarker() async throws {
            let root = tempDir()
            let repo = root.appending(path: Repo.nemotron3Diarization.folderName)
            let captured = Capture()
            let p = NemotronDiarizerProvisioner(
                rootDirectory: root, recorders: Self.recorders(captured: captured))

            #expect(await p.isInstalled(model: "fast128") == false)
            _ = try await drain(p, model: "fast128")

            #expect(captured.values == ["bundle=\(repo.path)", "sil=\(repo.path)"])
            let marker = try String(
                contentsOf: repo.appending(path: ModelNames.Nemotron3.weightsVersionFile), encoding: .utf8)
            #expect(marker.trimmingCharacters(in: .whitespacesAndNewlines) == ModelNames.Nemotron3.weightsVersion)
            let receipt = ModelInstallCoordinator.receiptURL(
                family: p.family, model: "fast128", primaryRoot: root)
            #expect(FileManager.default.fileExists(atPath: receipt.path))
            #expect(await p.isInstalled(model: "fast128") == true)
            removeTree(root)
        }

        @Test("a weights marker from another checkpoint reads as not installed")
        func markerMismatchIsNotInstalled() async throws {
            let root = tempDir()
            let repo = root.appending(path: Repo.nemotron3Diarization.folderName)
            let p = NemotronDiarizerProvisioner(
                rootDirectory: root, recorders: Self.recorders(captured: Capture()))
            _ = try await drain(p, model: "fast128")
            #expect(await p.isInstalled(model: "fast128") == true)

            try Data("preview-2026-06-01\n".utf8).write(
                to: repo.appending(path: ModelNames.Nemotron3.weightsVersionFile), options: .atomic)
            #expect(await p.isInstalled(model: "fast128") == false)
            removeTree(root)
        }

        @Test("a missing silence embedding reads as not installed")
        func missingSilenceEmbeddingIsNotInstalled() async throws {
            let root = tempDir()
            let repo = root.appending(path: Repo.nemotron3Diarization.folderName)
            let p = NemotronDiarizerProvisioner(
                rootDirectory: root, recorders: Self.recorders(captured: Capture()))
            _ = try await drain(p, model: "fast128")
            #expect(await p.isInstalled(model: "fast128") == true)

            try FileManager.default.removeItem(
                at: repo.appending(path: ModelNames.Nemotron3.silenceEmbeddingFile))
            #expect(await p.isInstalled(model: "fast128") == false)
            removeTree(root)
        }

        @Test("files left under another weights marker are discarded before the download")
        func staleCacheIsDiscardedBeforeInstall() async throws {
            let root = tempDir()
            let repo = root.appending(path: Repo.nemotron3Diarization.folderName)
            let stale = try installFile("stale.bin", in: repo)
            try Data("preview-2026-06-01\n".utf8).write(
                to: repo.appending(path: ModelNames.Nemotron3.weightsVersionFile), options: .atomic)
            let p = NemotronDiarizerProvisioner(
                rootDirectory: root, recorders: Self.recorders(captured: Capture()))
            _ = try await drain(p, model: "fast128")

            #expect(FileManager.default.fileExists(atPath: stale.path) == false)
            #expect(await p.isInstalled(model: "fast128") == true)
            removeTree(root)
        }

        @Test("loading an uninstalled model throws meeting-diarizer-missing without a download")
        func loadWithoutInstallThrowsMissing() async throws {
            let root = tempDir()
            var err: Error?
            do { _ = try await NemotronDiarizerProvisioner.loadModels(rootDirectory: root) } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "meeting-diarizer-missing")
            #expect(
                FileManager.default.fileExists(
                    atPath: root.appending(path: Repo.nemotron3Diarization.folderName).path) == false)
            removeTree(root)
        }

        @Test("unknown model id rejected")
        func unknownIdRejected() async throws {
            let root = tempDir()
            defer { removeTree(root) }
            let p = NemotronDiarizerProvisioner(
                rootDirectory: root, recorders: Self.recorders(captured: Capture()))
            var err: Error?
            do { _ = try await p.requiredBytes(model: "fast32") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-unknown")
            #expect(try await p.requiredBytes(model: "fast128") == NemotronDiarizerProvisioner.requiredModelBytes)
        }
    }

    // MARK: - Cohere

    @Suite("Cohere")
    struct CohereSuite {

        @Test("two vendor calls: pruned q8 bundle + vocab-only")
        func twoCalls() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

            let captured = Capture()
            let modelDirectory = root.appending(path: Repo.cohereTranscribeCoreml.folderName)
            let q8Dir = Repo.cohereTranscribeCoreml.folderName.components(separatedBy: "/").last ?? ""
            let recorders = CohereProvisioner.CohereRecorders(
                downloadQ8: { to, emit in
                    captured.append("q8|to=\(to.path)")
                    let q8 = to.appending(path: q8Dir)
                    for name in [
                        ModelNames.CohereTranscribe.encoderCompiledFile,
                        ModelNames.CohereTranscribe.decoderCacheExternalV2CompiledFile,
                    ] {
                        try installFile(name, in: q8)
                    }
                    emit(1.0)
                },
                downloadVocab: { to, emit in
                    captured.append("vocab|to=\(to.path)")
                    try installFile(ModelNames.CohereTranscribe.vocab, in: to)
                    emit(1.0)
                }
            )
            let p = CohereProvisioner(modelsDirectory: root, recorders: recorders)

            #expect(try await p.requiredBytes(model: "q8") == 2_189_426_884)
            _ = try await drain(p, model: "q8")

            #expect(captured.values.count == 2)
            #expect(captured.values[0].hasPrefix("q8|"))
            #expect(captured.values[1].hasPrefix("vocab|"))
            #expect(captured.values[0] == "q8|to=\(modelDirectory.deletingLastPathComponent().path)")
            #expect(captured.values[1] == "vocab|to=\(modelDirectory.path)")
            #expect(await p.isInstalled(model: "q8") == true)
            removeTree(root)
        }

        @Test("unknown model id rejected")
        func unknownIdRejected() async throws {
            let root = tempDir()
            let recorders = CohereProvisioner.CohereRecorders(
                downloadQ8: { _, _ in }, downloadVocab: { _, _ in }
            )
            let p = CohereProvisioner(modelsDirectory: root, recorders: recorders)
            var err: Error?
            do { _ = try await drain(p, model: "fp16") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-unknown")
        }
    }

    // MARK: - Kokoro

    @Suite("Kokoro")
    struct KokoroSuite {

        @Test("fixtures refuse FluidAudio's shared G2P cache; the provisioner records the G2P root it is given")
        func g2pFixturesStayOutOfTheSharedCache() throws {
            let shared = try #require(KokoroModelCache.g2pDirectory)
            #expect(throws: OutsideFixtureRoot.self) {
                try requireFixturePath(shared.appending(path: "g2p_vocab.json"))
            }
            let root = tempDir()
            let g2pDir = tempDir()
            defer {
                removeTree(root)
                removeTree(g2pDir)
            }
            let recorders = KokoroProvisioner.KokoroRecorders(
                ensureModels: { _, _, _ in }, ensureG2P: { _ in }, ensureLexicon: { _ in })
            #expect(
                KokoroProvisioner(modelsDirectory: root, g2pDirectory: g2pDir, recorders: recorders)
                    .g2pDirectory == g2pDir)
            #expect(KokoroProvisioner(modelsDirectory: root).g2pDirectory == shared)
            #expect(try requireFixturePath(g2pDir.appending(path: "g2p_vocab.json")).path.hasSuffix("g2p_vocab.json"))
        }

        @Test("three vendor ops recorded; receipt excludes lexicon")
        func threeOpsAndReceiptScope() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let g2pDir = tempDir()
            let modelFolder = Repo.kokoroAne.folderName

            let captured = Capture()
            let recorders = KokoroProvisioner.KokoroRecorders(
                ensureModels: { variant, dir, emit in
                    captured.append("models|variant=\(variant)")
                    for name in KokoroModelCache.requiredFiles {
                        try installFile("\(modelFolder)/\(name)", in: dir)
                    }
                    emit(1.0)
                },
                ensureG2P: { _ in
                    captured.append("g2p")
                    for name in KokoroModelCache.requiredG2PFiles {
                        try installFile(name, in: g2pDir)
                    }
                },
                ensureLexicon: { _ in
                    captured.append("lexicon")
                    do { try installFile("us_lexicon_cache.json", in: g2pDir) } catch {}
                }
            )
            let p = KokoroProvisioner(modelsDirectory: root, g2pDirectory: g2pDir, recorders: recorders)

            #expect(try await p.requiredBytes(model: "english") == 330_000_000)
            let progresses = try await drain(p, model: "english")
            #expect(progresses.last?.fraction == 1.0)

            #expect(captured.values == ["models|variant=english", "g2p", "lexicon"])
            #expect(await p.isInstalled(model: "english") == true)

            // Receipt has model + g2p roots, never the lexicon.
            let receipt = ModelInstallCoordinator.receiptURL(family: p.family, model: "english", primaryRoot: root)
            let data = try #require(try? Data(contentsOf: receipt))
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let roots = try #require(json["roots"] as? [[String: Any]])
            let rootLabels = Set(roots.compactMap { $0["label"] as? String })
            #expect(rootLabels == ["model", "g2p"])
            removeTree(root)
            removeTree(g2pDir)
        }

        @Test("monotonic progress across three segments")
        func monotonicProgress() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let g2pDir = tempDir()
            let modelFolder = Repo.kokoroAne.folderName

            let recorders = KokoroProvisioner.KokoroRecorders(
                ensureModels: { _, dir, emit in
                    for name in KokoroModelCache.requiredFiles {
                        try installFile("\(modelFolder)/\(name)", in: dir)
                    }
                    emit(0.5)
                    emit(1.0)
                },
                ensureG2P: { _ in
                    for name in KokoroModelCache.requiredG2PFiles {
                        try installFile(name, in: g2pDir)
                    }
                },
                ensureLexicon: { _ in
                    do { try installFile("us_lexicon_cache.json", in: g2pDir) } catch {}
                }
            )
            let p = KokoroProvisioner(modelsDirectory: root, g2pDirectory: g2pDir, recorders: recorders)
            let progresses = try await drain(p, model: "english")

            let fractions = progresses.compactMap { $0.fraction }
            for i in 1..<fractions.count {
                #expect(fractions[i] >= fractions[i - 1], "regression at \(i)")
            }
            #expect(fractions.last == 1.0)
            removeTree(root)
            removeTree(g2pDir)
        }

        @Test("missing g2p after install flips isInstalled to false")
        func missingG2PRejectsInstalled() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let g2pDir = tempDir()
            let modelFolder = Repo.kokoroAne.folderName

            let recorders = KokoroProvisioner.KokoroRecorders(
                ensureModels: { _, dir, _ in
                    for name in KokoroModelCache.requiredFiles {
                        try installFile("\(modelFolder)/\(name)", in: dir)
                    }
                },
                ensureG2P: { _ in
                    for name in KokoroModelCache.requiredG2PFiles {
                        try installFile(name, in: g2pDir)
                    }
                },
                ensureLexicon: { _ in }
            )
            let p = KokoroProvisioner(modelsDirectory: root, g2pDirectory: g2pDir, recorders: recorders)
            _ = try await drain(p, model: "english")
            #expect(await p.isInstalled(model: "english") == true)

            // Zap the G2P assets after install — receipt verification must catch it.
            for name in KokoroModelCache.requiredG2PFiles {
                try FileManager.default.removeItem(at: try requireFixturePath(g2pDir.appending(path: name)))
            }
            #expect(await p.isInstalled(model: "english") == false)
            removeTree(root)
            removeTree(g2pDir)
        }

        @Test("missing model files reject install (pre-receipt)")
        func missingModelFilesReject() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let g2pDir = tempDir()
            let modelFolder = Repo.kokoroAne.folderName

            let recorders = KokoroProvisioner.KokoroRecorders(
                ensureModels: { _, dir, _ in
                    // Write only one required file.
                    let name = KokoroModelCache.requiredFiles.first!
                    try installFile("\(modelFolder)/\(name)", in: dir)
                },
                ensureG2P: { _ in
                    for name in KokoroModelCache.requiredG2PFiles {
                        try installFile(name, in: g2pDir)
                    }
                },
                ensureLexicon: { _ in }
            )
            let p = KokoroProvisioner(modelsDirectory: root, g2pDirectory: g2pDir, recorders: recorders)
            var err: Error?
            do { _ = try await drain(p, model: "english") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-corrupt")
            #expect(failure.message.contains("kokoro"))
            removeTree(root)
            removeTree(g2pDir)
        }
    }

    // MARK: - Supertonic3

    @Suite("Supertonic3")
    struct Supertonic3Suite {

        @Test("ensureModels + all ten styles recorded")
        func onePlusTenCalls() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

            let captured = Capture()
            let modelFolder = Repo.supertonic3.folderName
            let recorders = Supertonic3Provisioner.Supertonic3Recorders(
                ensureModels: { dir, veVariant, emit in
                    captured.append("models|veVariant=\(veVariant)")
                    for name in Supertonic3ModelCache.requiredFiles {
                        try installFile("\(modelFolder)/\(name)", in: dir)
                    }
                    emit(0.5)
                    emit(1.0)
                },
                downloadStyle: { voice, dir in
                    captured.append("style|\(voice.rawValue)")
                    try installFile("\(modelFolder)/\(voice.fileName)", in: dir)
                }
            )
            let p = Supertonic3Provisioner(modelsDirectory: root, recorders: recorders)

            #expect(try await p.requiredBytes(model: Supertonic3ModelCache.downloadVariant) == 238_000_000)
            _ = try await drain(p, model: Supertonic3ModelCache.downloadVariant)

            #expect(captured.values[0] == "models|veVariant=\(Supertonic3ModelCache.downloadVariant)")
            let styleCalls = captured.values.filter { $0.hasPrefix("style|") }
            #expect(styleCalls.count == 10)
            #expect(await p.isInstalled(model: Supertonic3ModelCache.downloadVariant) == true)
            removeTree(root)
        }

        @Test("unknown model id rejected (rejects the FP16 default explicitly)")
        func unknownIdRejected() async throws {
            let root = tempDir()
            let recorders = Supertonic3Provisioner.Supertonic3Recorders(
                ensureModels: { _, _, _ in }, downloadStyle: { _, _ in }
            )
            let p = Supertonic3Provisioner(modelsDirectory: root, recorders: recorders)
            var err: Error?
            do { _ = try await drain(p, model: "fp16-dynamic") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-unknown")
        }

        @Test("missing style after install flips isInstalled to false")
        func missingStyleRejectsInstalled() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let modelFolder = Repo.supertonic3.folderName
            let deleted = Supertonic3Voice.f3

            let recorders = Supertonic3Provisioner.Supertonic3Recorders(
                ensureModels: { dir, _, _ in
                    for name in Supertonic3ModelCache.requiredFiles {
                        try installFile("\(modelFolder)/\(name)", in: dir)
                    }
                },
                downloadStyle: { voice, dir in
                    try installFile("\(modelFolder)/\(voice.fileName)", in: dir)
                }
            )
            let p = Supertonic3Provisioner(modelsDirectory: root, recorders: recorders)
            _ = try await drain(p, model: Supertonic3ModelCache.downloadVariant)
            #expect(await p.isInstalled(model: Supertonic3ModelCache.downloadVariant) == true)

            let toDelete = root.appending(path: "\(modelFolder)/\(deleted.fileName)")
            try FileManager.default.removeItem(at: toDelete)
            #expect(await p.isInstalled(model: Supertonic3ModelCache.downloadVariant) == false)
            removeTree(root)
        }
    }

    // MARK: - PocketTTS

    @Suite("PocketTTS")
    struct PocketTTSSuite {

        @Test("ensureModels takes parent-of-Models, isInstalled agrees")
        func parentOfModelsLayout() async throws {
            let root = tempDir()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

            let captured = Capture()
            let expected = PocketTTSModelCache.resolvedModelDirectory(for: root)
            let recorders = PocketTTSProvisioner.PocketTTSRecorders(
                ensureModels: { language, dir, emit in
                    captured.append("lang=\(language.rawValue)|dir=\(dir.path)")
                    for name in PocketTTSModelCache.requiredFiles {
                        try installFile(name, in: expected)
                    }
                    emit(1.0)
                    return expected
                }
            )
            let p = PocketTTSProvisioner(modelsDirectory: root, recorders: recorders)

            // The measured value from the 2026-08-21 real-install smoke (938.4 MB on disk),
            // replacing the app-era 549 MB estimate.
            #expect(try await p.requiredBytes(model: "english") == 983_974_733)
            _ = try await drain(p, model: "english")

            #expect(captured.values == ["lang=english|dir=\(root.path)"])
            #expect(await p.isInstalled(model: "english") == true)
            removeTree(root)
        }

        @Test("unknown model id rejected")
        func unknownIdRejected() async throws {
            let root = tempDir()
            let recorders = PocketTTSProvisioner.PocketTTSRecorders(
                ensureModels: { _, _, _ in URL(fileURLWithPath: "/dev/null") }
            )
            let p = PocketTTSProvisioner(modelsDirectory: root, recorders: recorders)
            var err: Error?
            do { _ = try await drain(p, model: "french") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-unknown")
        }
    }

    // MARK: - Shared mechanics

    @Suite("Shared install mechanics")
    struct SharedSuite {

        @Test("removal failure surfaces and keeps the receipt")
        func removalFailureSurfacesAndKeepsReceipt() throws {
            let root = tempDir()
            let model = root.appending(path: "model")
            let receipt = ModelInstallCoordinator.receiptURL(
                family: ModuleID(rawValue: "parakeet"), model: "v3", primaryRoot: root)
            try FileManager.default.createDirectory(
                at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("receipt".utf8).write(to: receipt)

            var failure: EngineFailure?
            do {
                try ModelProvisionerRemoval.remove(
                    model, module: .stt, removeItem: { _ in throw RemovalError.failed })
            } catch {
                failure = error
            }
            #expect(failure?.code == "model-remove-failed")
            #expect(FileManager.default.fileExists(atPath: receipt.path))
            removeTree(root)
        }

        @Test("removing a missing model succeeds")
        func removalOfMissingModelSucceeds() throws {
            let missing = tempDir().appending(path: "does-not-exist")
            try ModelProvisionerRemoval.remove(
                missing, module: .stt,
                removeItem: { _ in
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)
                })
            removeTree(missing)
        }

        @Test("in-flight guard blocks concurrent installs for the same family+model")
        func inFlightGuard() throws {
            let family = ModuleID(rawValue: "parakeet")
            try ModelInstallCoordinator.guardInFlight(family: family, model: "v3", module: .stt)
            var err: Error?
            do {
                try ModelInstallCoordinator.guardInFlight(family: family, model: "v3", module: .stt)
            } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-install-in-flight")
            // A different model is not blocked.
            try ModelInstallCoordinator.guardInFlight(family: family, model: "v3-custom", module: .stt)
            // After release the original is available again.
            ModelInstallCoordinator.releaseInFlight(family: family, model: "v3")
            ModelInstallCoordinator.releaseInFlight(family: family, model: "v3-custom")
            try ModelInstallCoordinator.guardInFlight(family: family, model: "v3", module: .stt)
            ModelInstallCoordinator.releaseInFlight(family: family, model: "v3")
        }

        @Test("cancellation error and URLError.cancelled both map to cancelled code")
        func cancellationErrorMaps() throws {
            let stt = ModuleID(rawValue: "whisperkit")
            let e1 = ModelInstallCoordinator.mapDownloadError(
                CancellationError(), family: stt, module: .stt)
            #expect(e1.code == "model-download-cancelled")
            let e2 = ModelInstallCoordinator.mapDownloadError(
                URLError(.cancelled), family: stt, module: .stt)
            #expect(e2.code == "model-download-cancelled")
        }

        @Test("Progress: segment-mapped, monotonic, ends at 1")
        func progressNeverRegresses() {
            let collector = ProgressCollector()
            let emitter = ModelInstallCoordinator.ProgressBar(
                boundaries: [0.0, 0.5, 0.9],
                emit: { collector.append($0.fraction ?? -1) }
            )
            emitter.emit(0.0, inSegment: 0)
            emitter.emit(1.0, inSegment: 0)
            emitter.emit(0.0, inSegment: 1)
            emitter.emit(0.5, inSegment: 1)
            emitter.emit(1.0, inSegment: 1)
            emitter.finish()
            #expect(collector.values == [0.0, 0.5, 0.5, 0.7, 0.9, 1.0])
        }

        @Test("requiredBytes rejects unknown ids for fixed families")
        func unknownIdBudget() async throws {
            let root = tempDir()
            let p = ParakeetProvisioner(modelsDirectory: root)
            var err: Error?
            do { _ = try await p.requiredBytes(model: "fp16") } catch { err = error }
            let failure = try #require(err as? EngineFailure)
            #expect(failure.code == "model-unknown")
            _ = try await p.requiredBytes(model: "v3")
        }
    }
}

// MARK: - Test helpers

private enum RemovalError: Error, Sendable {
    case failed
}

/// Temporary directory unique to each test invocation. Its *parent* is the
/// unique component so the receipt (`.viky-receipts`, stored at
/// `primaryRoot.parent`) and Parakeet's resolved dir (stored at
/// `primaryRoot.parent/<folderName>`) land inside it — every test's on-disk
/// footprint is one `rm -rf` of the parent.
private func tempDir() -> URL {
    let parent = FileManager.default.temporaryDirectory
        .appending(path: "viky-prov-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    return parent.appending(path: "work")
}

/// Removes the unique parent of a `tempDir()` result, taking the receipt and
/// any resolved-model directories that live one level above the work dir with it.
private func removeTree(_ workDir: URL) {
    do {
        try FileManager.default.removeItem(at: try requireFixturePath(workDir.deletingLastPathComponent()))
    } catch let refusal as OutsideFixtureRoot {
        Issue.record(refusal)
    } catch {}
}

private struct OutsideFixtureRoot: Error, CustomStringConvertible {
    let url: URL
    var description: String {
        "\(url.path) is outside the temporary directory \(FileManager.default.temporaryDirectory.path); "
            + "provisioner fixtures write and delete only there"
    }
}

@discardableResult
private func requireFixturePath(_ candidate: URL) throws -> URL {
    let root = try canonicalComponents(of: FileManager.default.temporaryDirectory)
    let path = try canonicalComponents(of: candidate)
    guard path.count > root.count, Array(path.prefix(root.count)) == root else {
        throw OutsideFixtureRoot(url: candidate)
    }
    return candidate
}

private func canonicalComponents(of target: URL) throws -> [String] {
    guard !target.pathComponents.contains(where: { $0 == "." || $0 == ".." }) else {
        throw OutsideFixtureRoot(url: target)
    }
    var existing = target
    var missingTail: [String] = []
    while (try? FileManager.default.attributesOfItem(atPath: existing.path)) == nil {
        guard existing.pathComponents.count > 1 else { throw OutsideFixtureRoot(url: target) }
        missingTail.insert(existing.lastPathComponent, at: 0)
        existing = existing.deletingLastPathComponent()
    }
    guard let resolved = realpath(existing.path, nil) else { throw OutsideFixtureRoot(url: target) }
    defer { free(resolved) }
    return URL(fileURLWithPath: String(cString: resolved)).pathComponents + missingTail
}

/// Writes `name` relative to `dir`, creating the right on-disk shape for the
/// receipt's structural validation: `.mlmodelc` → a directory holding
/// `coremldata.bin`; a bare directory (e.g. PocketTTS `constants_bin`) → a
/// directory holding a placeholder; anything else → a flat file. Deterministic
/// 128 bytes per unit so sizes round-trip through the receipt.
@discardableResult
private func installFile(_ name: String, in dir: URL, byte: UInt8 = 0xAB) throws -> URL {
    let kind = ModelInstallCoordinator.receiptKind(for: name)
    let target = try requireFixturePath(dir.appending(path: name))
    let body = Data(repeating: byte, count: 128)
    switch kind {
    case "mlmodelc":
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try body.write(to: target.appending(path: "coremldata.bin"), options: .atomic)
    case "dir":
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try body.write(to: target.appending(path: ".keep"), options: .atomic)
    case "json":
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"test\":true}".utf8).write(to: target, options: .atomic)
    default:  // "bin"
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.write(to: target, options: .atomic)
    }
    return target
}

/// Writes FluidAudio's revision marker the way its downloader does (revision plus a newline).
private func writeRevisionMarker(_ revision: String, in dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data((revision + "\n").utf8).write(
        to: dir.appending(path: ".fluidaudio-revision"), options: .atomic)
}

/// Drives an install stream to completion, returning every progress frame.
private func drain<P: ModelProvisioner>(_ p: P, model: String) async throws -> [ModelInstallProgress] {
    var out: [ModelInstallProgress] = []
    for try await progress in p.install(model: model) {
        out.append(progress)
    }
    return out
}

/// Thread-safe recorder-arg capture.
private final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.withLock { items.append(s) } }
    var values: [String] { lock.withLock { items } }
}

/// Thread-safe progress fraction collector.
private final class ProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Double] = []
    func append(_ v: Double) { lock.withLock { items.append(v) } }
    var values: [Double] { lock.withLock { items } }
}
