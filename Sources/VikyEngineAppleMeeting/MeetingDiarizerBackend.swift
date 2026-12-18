import FluidAudio
import Foundation
import VikyEngineAppleDiarization
import VikyEngineAppleFluidSupport
import VikyEngineCore
import os

private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "meeting-labelling")

/// Streams one lane's audio through a speaker diarizer.
package protocol MeetingStreamingDiarizer: Sendable {
    /// Speaker slots per output frame (8 for Nemotron).
    var slotCount: Int { get }
    /// Seconds per output frame (0.01 for Nemotron).
    var frameSeconds: Double { get }
    /// Buffers `samples` (16 kHz mono, contiguous with everything appended before) and returns the
    /// newly finalized probabilities, frames × slotCount, row-major.
    func append(_ samples: [Float]) async throws -> [Float]
    /// Returns the remaining frames; the stream is over afterwards.
    func finish() async throws -> [Float]
}

/// Turns one voice's solo speech into a voice embedding.
package protocol MeetingSpeakerEmbedder: Sendable {
    /// L2-normalized; at most 160 000 samples (10 s at 16 kHz) in.
    func embedding(for samples: [Float]) async throws -> [Float]
}

/// The diarizer and embedder a labeller runs on, loaded once per meeting or offline pass.
package struct MeetingLabellingBackend: Sendable {
    /// Loads a backend from the Nemotron models root and, when non-nil, the pyannote folder.
    package typealias Loader =
        @Sendable (_ diarizerRootDirectory: URL, _ embedderModelsDirectory: URL?) async throws ->
        MeetingLabellingBackend

    package let makeDiarizer: @Sendable () async throws -> any MeetingStreamingDiarizer
    /// Nil when no voice matching runs: no embedder folder given, or its models failed to load.
    package let makeEmbedder: (@Sendable () async throws -> any MeetingSpeakerEmbedder)?

    package init(
        makeDiarizer: @escaping @Sendable () async throws -> any MeetingStreamingDiarizer,
        makeEmbedder: (@Sendable () async throws -> any MeetingSpeakerEmbedder)?
    ) {
        self.makeDiarizer = makeDiarizer
        self.makeEmbedder = makeEmbedder
    }

    /// One shared Nemotron host for every lane; WeSpeaker from the pyannote folder. An embedder
    /// that fails to load leaves labelling running without voice matching.
    package static let production: Loader = { diarizerRootDirectory, embedderModelsDirectory in
        let host = try await NemotronDiarizationHost.load(rootDirectory: diarizerRootDirectory)
        var embedderModels: DiarizerModels?
        if let embedderModelsDirectory {
            do {
                embedderModels = try await OfflinePin.withPinned {
                    try await DiarizerModels.load(from: embedderModelsDirectory)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log.error("meeting.labelling embedder=unavailable reason=load-failed")
            }
        }
        let makeEmbedder: (@Sendable () async throws -> any MeetingSpeakerEmbedder)? =
            embedderModels.map { models in { @Sendable in WeSpeakerEmbedder(models: models) } }
        return MeetingLabellingBackend(
            makeDiarizer: { await host.makeStream() },
            makeEmbedder: makeEmbedder)
    }
}

/// Owns the one loaded Nemotron model and every lane's `Nemotron3Diarizer`, and serializes all of
/// their calls. `Nemotron3Models` reuses its input arrays and output backings on every prediction,
/// so two diarizers must never predict on it at once; one after the other is safe because each
/// call rewrites every input (`optimizedCopy(pad: true)` plus the three length scalars) before it
/// predicts and copies the outputs out before it returns, and all stream state lives in the
/// diarizer (`Nemotron3StreamingState`, the streaming front end), not in the models value.
package actor NemotronDiarizationHost {
    private let config = NemotronDiarizerProvisioner.config
    private let models: Nemotron3Models
    private var streams: [Int: Nemotron3Diarizer] = [:]
    private var nextStream = 0

    private init(models: sending Nemotron3Models) {
        self.models = models
    }

    /// Loads the installed model offline-pinned; throws `meeting-diarizer-missing` when absent.
    package static func load(rootDirectory: URL) async throws -> NemotronDiarizationHost {
        NemotronDiarizationHost(models: try await NemotronDiarizerProvisioner.loadModels(rootDirectory: rootDirectory))
    }

    /// A new, independent diarization stream on the shared model.
    package func makeStream() -> NemotronStreamingDiarizer {
        let id = nextStream
        nextStream += 1
        streams[id] = Nemotron3Diarizer(config: config, models: models)
        return NemotronStreamingDiarizer(host: self, stream: id, slotCount: config.numSpeakers)
    }

    fileprivate func append(_ samples: [Float], stream id: Int) throws -> [Float] {
        let diarizer = try stream(id)
        diarizer.appendAudio(samples)
        return try diarizer.processBufferedAudio().flatMap(\.probabilities)
    }

    fileprivate func finish(stream id: Int) throws -> [Float] {
        let diarizer = try stream(id)
        streams[id] = nil
        return try diarizer.finishStream().flatMap(\.probabilities)
    }

    private func stream(_ id: Int) throws -> Nemotron3Diarizer {
        guard let diarizer = streams[id] else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "meeting-diarizer-stream-closed",
                message: "diarization stream=\(id) was already finished")
        }
        return diarizer
    }
}

/// One lane's handle on the shared Nemotron host.
package struct NemotronStreamingDiarizer: MeetingStreamingDiarizer {
    private let host: NemotronDiarizationHost
    private let stream: Int
    package let slotCount: Int
    /// Nemotron's high-resolution output frame (`Nemotron3Config.outputFrameSeconds`).
    package let frameSeconds = 0.01

    fileprivate init(host: NemotronDiarizationHost, stream: Int, slotCount: Int) {
        self.host = host
        self.stream = stream
        self.slotCount = slotCount
    }

    package func append(_ samples: [Float]) async throws -> [Float] {
        try await host.append(samples, stream: stream)
    }

    package func finish() async throws -> [Float] {
        try await host.finish(stream: stream)
    }
}

/// FluidAudio's pyannote/WeSpeaker embedding model used only as an embedder:
/// `DiarizerManager.extractSpeakerEmbedding(from:)`, 256-d. Its output is not unit length despite
/// its documentation, so it is L2-normalized here before it is matched or stored.
package actor WeSpeakerEmbedder: MeetingSpeakerEmbedder {
    private let manager: DiarizerManager

    package init(models: DiarizerModels) {
        let manager = DiarizerManager()
        manager.initialize(models: models)
        self.manager = manager
    }

    package func embedding(for samples: [Float]) throws -> [Float] {
        MeetingSpeakerMatcher.normalized(try manager.extractSpeakerEmbedding(from: samples))
    }
}
