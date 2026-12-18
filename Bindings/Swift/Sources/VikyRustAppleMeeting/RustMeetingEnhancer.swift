import Foundation
import VikyEngineAppleMeeting
import VikyEngineCore
import VikyRustCore

public struct RustMeetingEnhancer: Sendable {
    public typealias DecoderFactory = MeetingEnhancer.DecoderFactory
    package typealias LabellingFactory = @Sendable (MeetingLabellingModules) -> any RustMeetingLabelling

    private let makeDecoder: DecoderFactory
    private let makeLabelling: LabellingFactory
    private let host: MeetingPassHost

    public init(makeDecoder: @escaping DecoderFactory, blockSeconds: Double = 300, maxTurnSeconds: Double) {
        self.init(
            makeDecoder: makeDecoder, blockSeconds: blockSeconds, maxTurnSeconds: maxTurnSeconds,
            makeLabelling: { AppleMeetingLabelling(modules: $0) })
    }

    package init(
        makeDecoder: @escaping DecoderFactory, blockSeconds: Double = 300, maxTurnSeconds: Double,
        makeLabelling: @escaping LabellingFactory
    ) {
        precondition(blockSeconds.isFinite && blockSeconds > 0)
        precondition(maxTurnSeconds.isFinite && maxTurnSeconds > 0)
        self.makeDecoder = makeDecoder
        self.makeLabelling = makeLabelling
        self.host = MeetingPassHost(
            archives: AppleMeetingArchives(), blockSeconds: blockSeconds, maxTurnSeconds: maxTurnSeconds)
    }

    public func run(
        _ request: MeetingEnhancementRequest,
        progress: @escaping @Sendable (MeetingEnhancementStage, Double) -> Void
    ) async throws -> MeetingEnhancementResult {
        let labelling = makeLabelling(
            MeetingLabellingModules(
                diarizerRootDirectory: request.diarizerRootDirectory,
                embedderModelsDirectory: request.embedderModelsDirectory, makeDecoder: makeDecoder,
                vocabulary: request.vocabulary))
        return try await host.label(
            request.archives, knownSpeakers: request.knownSpeakers, labelling: labelling, progress: progress)
    }

    public func repairSeams(
        _ segments: [MeetingTranscriptSegment], archives: [MeetingAudioSource: URL], gridSeconds: Double,
        vocabulary: [String] = []
    ) async -> [MeetingTranscriptSegment] {
        let decoder = MeetingTurnDecoder(makeDecoder: makeDecoder, vocabulary: vocabulary)
        return await host.repairSeams(segments, archives: archives, gridSeconds: gridSeconds) {
            try await decoder.decode($0)
        }
    }
}
