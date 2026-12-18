internal import VikyBridge
import VikyEngineCore
import VikyRustCore

struct RecognitionAttempt: Sendable, Hashable {
    let part: UInt32
    let number: UInt32
}

struct RecognitionDecodeRequest: Sendable {
    let operation: UInt64
    let samples: Range<Int>
    let trailingSilence: Int
    let language: String?
    let prompt: String?
}

struct RecognitionField: Sendable {
    let name: String
    let value: String
}

struct RecognitionUpload: Sendable {
    let url: String
    let credential: RecognitionCredential
    let fields: [RecognitionField]
    let format: RecognitionAudioFormat
    let timeoutSeconds: Double
}

enum RecognitionAudioFormat: Sendable {
    case wav
    case aac
    case pcm16

    var bridgeTag: UInt32 {
        switch self {
        case .wav: VE_STT_FORMAT_WAV
        case .aac: VE_STT_FORMAT_AAC
        case .pcm16: VE_STT_FORMAT_PCM16
        }
    }

    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_STT_FORMAT_WAV: self = .wav
        case VE_STT_FORMAT_AAC: self = .aac
        case VE_STT_FORMAT_PCM16: self = .pcm16
        default: unknownTag(bridgeTag, "recognition audio format")
        }
    }
}

enum RecognitionCredential: Sendable {
    case none
    case bearer
    case xiAPIKey

    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_STT_CREDENTIAL_NONE: self = .none
        case VE_STT_CREDENTIAL_BEARER: self = .bearer
        case VE_STT_CREDENTIAL_XI_API_KEY: self = .xiAPIKey
        default: unknownTag(bridgeTag, "recognition credential")
        }
    }
}

enum RecognitionCompletion: Sendable {
    case transcribed(STTResult)
    case failed(EngineFailure)
    case cancelled

    func get() throws -> STTResult {
        switch self {
        case .transcribed(let result): return result
        case .failed(let failure): throw failure
        case .cancelled: throw CancellationError()
        }
    }
}

enum RecognitionEffect: Sendable {
    case decode(RecognitionDecodeRequest)
    case abortDecode(UInt64)
    case discardAudio(before: Int)
    case update(STTResult)
    case encode(RecognitionAttempt, samples: Range<Int>, format: RecognitionAudioFormat)
    case send(RecognitionAttempt, RecognitionUpload)
    case wait(RecognitionAttempt, seconds: Double)
    case abortAttempt(RecognitionAttempt)
    case releasePayload(part: UInt32)
    case open(url: String, credential: RecognitionCredential)
    case sendText(String)
    case startAudio
    case close
    case finish(RecognitionCompletion)

    static func copy(_ batch: VeRecognitionBatch) -> [RecognitionEffect] {
        UnsafeBufferPointer(start: batch.effects, count: Int(batch.count)).map { RecognitionEffect($0) }
    }

    private init(_ record: VeRecognitionEffect) {
        let attempt = RecognitionAttempt(part: record.part, number: record.number)
        switch record.tag {
        case VE_STT_EFFECT_DECODE:
            self = .decode(
                RecognitionDecodeRequest(
                    operation: record.operation,
                    samples: record.samples,
                    trailingSilence: Int(record.trailing_silence),
                    language: record.language.string,
                    prompt: record.prompt.string))
        case VE_STT_EFFECT_ABORT_DECODE: self = .abortDecode(record.operation)
        case VE_STT_EFFECT_DISCARD_AUDIO: self = .discardAudio(before: Int(record.sample_end))
        case VE_STT_EFFECT_UPDATE: self = .update(STTResult(record.transcript.pointee))
        case VE_STT_EFFECT_ENCODE:
            self = .encode(
                attempt, samples: record.samples, format: RecognitionAudioFormat(bridgeTag: record.format))
        case VE_STT_EFFECT_SEND:
            self = .send(
                attempt,
                RecognitionUpload(
                    url: record.text.required,
                    credential: RecognitionCredential(bridgeTag: record.credential),
                    fields: UnsafeBufferPointer(start: record.fields, count: Int(record.field_count)).map {
                        RecognitionField(name: $0.name.required, value: $0.value.required)
                    },
                    format: RecognitionAudioFormat(bridgeTag: record.format),
                    timeoutSeconds: record.seconds))
        case VE_STT_EFFECT_WAIT: self = .wait(attempt, seconds: record.seconds)
        case VE_STT_EFFECT_ABORT_ATTEMPT: self = .abortAttempt(attempt)
        case VE_STT_EFFECT_RELEASE_PAYLOAD: self = .releasePayload(part: record.part)
        case VE_STT_EFFECT_OPEN:
            self = .open(
                url: record.text.required, credential: RecognitionCredential(bridgeTag: record.credential))
        case VE_STT_EFFECT_SEND_TEXT: self = .sendText(record.text.required)
        case VE_STT_EFFECT_START_AUDIO: self = .startAudio
        case VE_STT_EFFECT_CLOSE: self = .close
        case VE_STT_EFFECT_FINISH: self = .finish(RecognitionCompletion(record))
        default: unknownTag(record.tag, "recognition effect")
        }
    }
}

extension RecognitionCompletion {
    fileprivate init(_ record: VeRecognitionEffect) {
        switch record.completion {
        case VE_STT_COMPLETION_TRANSCRIBED: self = .transcribed(STTResult(record.transcript.pointee))
        case VE_STT_COMPLETION_FAILED: self = .failed(EngineFailure(record.failure.pointee))
        case VE_STT_COMPLETION_CANCELLED: self = .cancelled
        default: unknownTag(record.completion, "recognition completion")
        }
    }
}

extension VeRecognitionEffect {
    fileprivate var samples: Range<Int> { Int(sample_start)..<Int(sample_end) }
}
