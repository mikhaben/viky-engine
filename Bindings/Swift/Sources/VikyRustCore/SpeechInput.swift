internal import VikyBridge
import VikyEngineCore

enum SpeechInput: Sendable {
    case speak(TTSRequest, adapter: UInt64, mode: SpeakMode)
    case cancel(TTSRequestID)
    case cancelAll
    case holdForCapture
    case releaseCaptureHold
    case configure(SessionPolicy)
    case run(UInt64, SpeechRunInput)
    case shutdown

    func record(in arena: BridgeArena) -> VeSpeechInput {
        var record = VeSpeechInput()
        switch self {
        case .speak(let request, let adapter, let mode):
            record.tag = VE_SPEECH_INPUT_SPEAK
            record.request = arena.text(request.id.rawValue)
            record.text = arena.text(request.text)
            record.voice = arena.text(request.voice)
            record.adapter = adapter
            switch mode {
            case .interrupt: record.mode = VE_SPEECH_MODE_INTERRUPT
            case .enqueue: record.mode = VE_SPEECH_MODE_ENQUEUE
            }
        case .cancel(let request):
            record.tag = VE_SPEECH_INPUT_CANCEL
            record.request = arena.text(request.rawValue)
        case .cancelAll:
            record.tag = VE_SPEECH_INPUT_CANCEL_ALL
        case .holdForCapture:
            record.tag = VE_SPEECH_INPUT_HOLD_FOR_CAPTURE
        case .releaseCaptureHold:
            record.tag = VE_SPEECH_INPUT_RELEASE_CAPTURE_HOLD
        case .configure(let policy):
            record.tag = VE_SPEECH_INPUT_CONFIGURE
            record.policy = arena.copy([policy.speechRecord])
        case .run(let run, let input):
            input.fill(&record, in: arena)
            record.run = run
        case .shutdown:
            record.tag = VE_SPEECH_INPUT_SHUTDOWN
        }
        return record
    }
}

enum SpeechRunInput: Sendable {
    case chunkReady(frames: Int, sampleRate: Double)
    case synthesisEnded
    case synthesisCancelled
    case synthesisFailed(EngineFailure)
    case outputOpened
    case outputOpenFailed(EngineFailure)
    case chunkEnqueued
    case enqueueFailed(EngineFailure)
    case firstFrameObserved
    case levelMeasured(AudioLevelSample)
    case playbackFinished(playedSeconds: Double)
    case playbackFailed(EngineFailure)
    case flushed(playedSeconds: Double)

    fileprivate func fill(_ record: inout VeSpeechInput, in arena: BridgeArena) {
        switch self {
        case .chunkReady(let frames, let sampleRate):
            record.tag = VE_SPEECH_INPUT_CHUNK_READY
            record.frames = UInt64(frames)
            record.sample_rate = sampleRate
        case .synthesisEnded:
            record.tag = VE_SPEECH_INPUT_SYNTHESIS_ENDED
        case .synthesisCancelled:
            record.tag = VE_SPEECH_INPUT_SYNTHESIS_CANCELLED
        case .synthesisFailed(let failure):
            record.tag = VE_SPEECH_INPUT_SYNTHESIS_FAILED
            record.failure = arena.copy([arena.record(failure)])
        case .outputOpened:
            record.tag = VE_SPEECH_INPUT_OUTPUT_OPENED
        case .outputOpenFailed(let failure):
            record.tag = VE_SPEECH_INPUT_OUTPUT_OPEN_FAILED
            record.failure = arena.copy([arena.record(failure)])
        case .chunkEnqueued:
            record.tag = VE_SPEECH_INPUT_CHUNK_ENQUEUED
        case .enqueueFailed(let failure):
            record.tag = VE_SPEECH_INPUT_ENQUEUE_FAILED
            record.failure = arena.copy([arena.record(failure)])
        case .firstFrameObserved:
            record.tag = VE_SPEECH_INPUT_FIRST_FRAME_OBSERVED
        case .levelMeasured(let level):
            record.tag = VE_SPEECH_INPUT_LEVEL_MEASURED
            record.rms = level.rms
            record.peak = level.peak
        case .playbackFinished(let playedSeconds):
            record.tag = VE_SPEECH_INPUT_PLAYBACK_FINISHED
            record.played_seconds = playedSeconds
        case .playbackFailed(let failure):
            record.tag = VE_SPEECH_INPUT_PLAYBACK_FAILED
            record.failure = arena.copy([arena.record(failure)])
        case .flushed(let playedSeconds):
            record.tag = VE_SPEECH_INPUT_FLUSHED
            record.played_seconds = playedSeconds
        }
    }
}

extension SessionPolicy {
    var speechRecord: VeSpeechPolicy {
        VeSpeechPolicy(queue_limit: Int64(speechQueueLimit), level_interval_seconds: levelEventInterval)
    }
}
