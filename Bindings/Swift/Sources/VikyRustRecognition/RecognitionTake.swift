import Foundation
internal import VikyBridge
import VikyEngineAppleSTTSupport
import VikyEngineCore
import VikyRustCore

struct RecognitionConfig: Sendable {
    enum Work: Sendable {
        case parakeet(streaming: Bool)
        case whisperKit
        case cohere
        case cohereNano(streaming: Bool)
        case openAICompatible(STTWireDescriptor, baseURL: String)
        case elevenLabs
        case xai
        case openAIRealtime
    }

    var work: Work
    var sampleRate: Double
    var hints: STTHints
    var languages = STTLanguageSupport.any
    var defaultLanguage: String?
    var model: String?
    var compress = false
    var credentialAvailable = false
    var detector: RecognitionSpeechDetector?
}

enum RecognitionInput: Sendable {
    case audio(Int)
    case audioEnded
    case decoded(UInt64, NativeDecodeResult)
    case decodeFailed(UInt64, EngineFailure)
    case decodeCancelled(UInt64)
    case encoded(RecognitionAttempt, byteCount: Int)
    case encodeFailed(RecognitionAttempt, String)
    case accepted(RecognitionAttempt, Data)
    case refused(RecognitionAttempt, EngineFailure)
    case attemptCancelled(RecognitionAttempt)
    case waitElapsed(RecognitionAttempt)
    case textFrame(String)
    case pcm16(Data)
    case transportFailed(String)
    case cancel
}

final class RecognitionTake: Sendable {
    let opening: [RecognitionEffect]
    private let handle: UInt64

    init(_ config: RecognitionConfig, samples: [Float] = []) throws(EngineFailure) {
        let arena = BridgeArena()
        var record = config.record(in: arena)
        var handle: UInt64 = 0
        var batch = VeRecognitionBatch()
        defer { ve_stt_release(&batch) }
        let status = samples.withUnsafeBufferPointer { samples in
            record.samples = VeSamples(data: samples.baseAddress, count: UInt64(samples.count))
            return withExtendedLifetime(arena) { ve_stt_create(&record, &handle, &batch) }
        }
        switch status {
        case VE_STATUS_OK:
            self.handle = handle
            opening = RecognitionEffect.copy(batch)
        case VE_STATUS_INCOMPATIBLE_ABI:
            throw EngineFailure(
                module: .stt,
                kind: .fatal,
                code: "bridge-abi-mismatch",
                message: "VikyRust expects bridge ABI \(VE_ABI_REVISION) but the linked archive provides "
                    + "\(ve_abi()); rebuild it with scripts/build-rust-bridge.sh")
        case VE_STATUS_POLICY_REJECTED:
            guard case .finish(.failed(let failure))? = RecognitionEffect.copy(batch).first else {
                preconditionFailure("the Rust bridge rejected a recognition take without naming the reason")
            }
            throw failure
        default:
            preconditionFailure("the Rust bridge refused a recognition take with status \(status)")
        }
    }

    deinit {
        _ = ve_stt_close(handle)
    }

    func step(
        _ input: RecognitionInput, samples: [Float] = [], evidence: RecognitionEvidence = .unavailable
    ) -> [RecognitionEffect] {
        let arena = BridgeArena()
        var record = input.record(in: arena)
        record.evidence = evidence.bridgeTag
        var batch = VeRecognitionBatch()
        defer { ve_stt_release(&batch) }
        let status = samples.withUnsafeBufferPointer { samples in
            input.bytes.withUnsafeBytes { bytes in
                record.samples = VeSamples(data: samples.baseAddress, count: UInt64(samples.count))
                record.bytes = bytes.bindMemory(to: UInt8.self).baseAddress
                record.byte_count = UInt64(bytes.count)
                return withExtendedLifetime(arena) { ve_stt_step(handle, &record, &batch) }
            }
        }
        switch status {
        case VE_STATUS_OK, VE_STATUS_CLOSED, VE_STATUS_POISONED:
            return RecognitionEffect.copy(batch)
        default:
            preconditionFailure("the Rust bridge refused a recognition input with status \(status)")
        }
    }
}

enum RecognitionBytes {
    static func encoded(
        _ samples: [Float], sampleRate: Double, format: RecognitionAudioFormat
    ) throws(EngineFailure) -> Data {
        var encoded = VeRecognitionBytes()
        let status = samples.withUnsafeBufferPointer { samples in
            ve_stt_encode_audio(
                format.bridgeTag, VeSamples(data: samples.baseAddress, count: UInt64(samples.count)), sampleRate,
                &encoded)
        }
        guard status == VE_STATUS_OK else {
            throw recognitionFailure(
                code: "stt-upload-encoding-failed",
                message: "the Rust bridge could not encode \(samples.count) samples at \(sampleRate) Hz "
                    + "(status \(status))")
        }
        return adopt(encoded, status: status)
    }

    static func formBody(boundary: String, fields: [RecognitionField], format: RecognitionAudioFormat, audio: Data)
        -> Data
    {
        let arena = BridgeArena()
        var form = VeRecognitionForm()
        form.boundary = arena.text(boundary)
        form.field_count = UInt64(fields.count)
        form.fields = arena.copy(
            fields.map { VeRecognitionField(name: arena.text($0.name), value: arena.text($0.value)) })
        form.format = format.bridgeTag
        var body = VeRecognitionBytes()
        let status = audio.withUnsafeBytes { bytes in
            form.audio = bytes.bindMemory(to: UInt8.self).baseAddress
            form.audio_count = UInt64(bytes.count)
            return withExtendedLifetime(arena) { ve_stt_form_body(&form, &body) }
        }
        return adopt(body, status: status)
    }

    private static func adopt(_ bytes: VeRecognitionBytes, status: Int32) -> Data {
        var bytes = bytes
        guard status == VE_STATUS_OK else {
            ve_stt_release_bytes(&bytes)
            preconditionFailure("the Rust bridge refused to build an upload with status \(status)")
        }
        guard bytes.count > 0, let pointer = bytes.data else {
            ve_stt_release_bytes(&bytes)
            return Data()
        }
        let owner = OwnedBridgeBytes(bytes)
        return Data(
            bytesNoCopy: UnsafeMutableRawPointer(mutating: pointer),
            count: Int(bytes.count),
            deallocator: .custom { _, _ in withExtendedLifetime(owner) {} })
    }
}

private final class OwnedBridgeBytes: @unchecked Sendable {
    private var bytes: VeRecognitionBytes

    init(_ bytes: VeRecognitionBytes) {
        self.bytes = bytes
    }

    deinit {
        ve_stt_release_bytes(&bytes)
    }
}

extension RecognitionConfig {
    fileprivate func record(in arena: BridgeArena) -> VeRecognitionConfig {
        var record = VeRecognitionConfig()
        record.abi_revision = VE_ABI_REVISION
        record.join = VE_STT_JOIN_SINGLE_SPACE
        record.compress = compress ? 1 : 0
        record.credential_available = credentialAvailable ? 1 : 0
        record.sample_rate = sampleRate
        record.hints.language = arena.text(hints.language)
        record.hints.context = arena.text(hints.context)
        record.hints.term_count = UInt64(hints.terms.count)
        record.hints.terms = arena.copy(hints.terms.map { arena.text($0) })
        if let codes = languages.codes {
            record.languages.has_codes = 1
            record.languages.code_count = UInt64(codes.count)
            record.languages.codes = arena.copy(codes.map { arena.text($0) })
        }
        record.languages.default_code = arena.text(defaultLanguage)
        record.model = arena.text(model)
        if let detector {
            record.detector = arena.text(detector.id)
            record.detector_qualified = detector.qualified ? 1 : 0
        }
        switch work {
        case .parakeet(let streaming):
            record.take = streaming ? VE_STT_TAKE_STREAMING : VE_STT_TAKE_BATCH
            record.engine = VE_STT_ENGINE_PARAKEET
        case .whisperKit:
            record.take = VE_STT_TAKE_BATCH
            record.engine = VE_STT_ENGINE_WHISPER_KIT
        case .cohere:
            record.take = VE_STT_TAKE_BATCH
            record.engine = VE_STT_ENGINE_COHERE
        case .cohereNano(let streaming):
            record.take = streaming ? VE_STT_TAKE_STREAMING : VE_STT_TAKE_BATCH
            record.engine = VE_STT_ENGINE_COHERE_NANO
            record.join = VE_STT_JOIN_SCRIPT_AWARE
        case .openAICompatible(let descriptor, let baseURL):
            record.take = VE_STT_TAKE_CLOUD
            record.engine = VE_STT_ENGINE_OPENAI_COMPATIBLE
            record.base_url = arena.text(baseURL)
            record.descriptor = arena.copy([descriptor.record(in: arena)])
        case .elevenLabs:
            record.take = VE_STT_TAKE_CLOUD
            record.engine = VE_STT_ENGINE_ELEVEN_LABS
        case .xai:
            record.take = VE_STT_TAKE_CLOUD
            record.engine = VE_STT_ENGINE_XAI
        case .openAIRealtime:
            record.take = VE_STT_TAKE_REALTIME
            record.engine = VE_STT_ENGINE_OPENAI_REALTIME
        }
        return record
    }
}

extension STTWireDescriptor {
    fileprivate func record(in arena: BridgeArena) -> VeRecognitionDescriptor {
        var record = VeRecognitionDescriptor()
        record.name = arena.text(name)
        record.language_field = arena.text(languageField)
        record.prompt_field = arena.text(promptField)
        if let promptCharacterLimit {
            record.has_prompt_character_limit = 1
            record.prompt_character_limit = UInt64(promptCharacterLimit)
        }
        switch vocabulary {
        case .prompt: record.vocabulary = VE_STT_VOCABULARY_PROMPT
        case .unsupported: record.vocabulary = VE_STT_VOCABULARY_UNSUPPORTED
        case .repeatedField(let name, let limit):
            record.vocabulary = VE_STT_VOCABULARY_REPEATED_FIELD
            record.vocabulary_field = arena.text(name)
            if let limit {
                record.has_vocabulary_limit = 1
                record.vocabulary_limit = UInt64(limit)
            }
        }
        if let uploadByteCeiling {
            record.has_upload_byte_ceiling = 1
            record.upload_byte_ceiling = UInt64(uploadByteCeiling)
        }
        record.requires_key = requiresKey ? 1 : 0
        record.segment_seconds = segmentSeconds
        return record
    }
}

extension RecognitionEvidence {
    fileprivate var bridgeTag: UInt32 {
        switch self {
        case .unavailable: VE_STT_EVIDENCE_UNAVAILABLE
        case .noSpeech: VE_STT_EVIDENCE_NO_SPEECH
        case .speech: VE_STT_EVIDENCE_SPEECH
        }
    }
}

extension RecognitionInput {
    fileprivate var bytes: Data {
        switch self {
        case .accepted(_, let body): body
        case .pcm16(let audio): audio
        default: Data()
        }
    }

    fileprivate func record(in arena: BridgeArena) -> VeRecognitionInput {
        var record = VeRecognitionInput()
        func tag(_ tag: UInt32, for attempt: RecognitionAttempt) {
            record.tag = tag
            record.part = attempt.part
            record.number = attempt.number
        }
        switch self {
        case .audio(let count):
            record.tag = VE_STT_INPUT_AUDIO
            record.count = UInt64(count)
        case .audioEnded:
            record.tag = VE_STT_INPUT_AUDIO_ENDED
        case .decoded(let operation, let decoded):
            record.tag = VE_STT_INPUT_DECODED
            record.operation = operation
            record.decode = arena.copy([arena.record(decoded)])
        case .decodeFailed(let operation, let failure):
            record.tag = VE_STT_INPUT_DECODE_FAILED
            record.operation = operation
            record.failure = arena.copy([arena.record(failure)])
        case .decodeCancelled(let operation):
            record.tag = VE_STT_INPUT_DECODE_CANCELLED
            record.operation = operation
        case .encoded(let attempt, let byteCount):
            tag(VE_STT_INPUT_ENCODED, for: attempt)
            record.count = UInt64(byteCount)
        case .encodeFailed(let attempt, let detail):
            tag(VE_STT_INPUT_ENCODE_FAILED, for: attempt)
            record.text = arena.text(detail)
        case .accepted(let attempt, _):
            tag(VE_STT_INPUT_ACCEPTED, for: attempt)
        case .refused(let attempt, let failure):
            tag(VE_STT_INPUT_REFUSED, for: attempt)
            record.failure = arena.copy([arena.record(failure)])
            record.jitter = Double.random(in: 0...1)
        case .attemptCancelled(let attempt):
            tag(VE_STT_INPUT_ATTEMPT_CANCELLED, for: attempt)
        case .waitElapsed(let attempt):
            tag(VE_STT_INPUT_WAIT_ELAPSED, for: attempt)
        case .textFrame(let frame):
            record.tag = VE_STT_INPUT_TEXT_FRAME
            record.text = arena.text(frame)
        case .pcm16:
            record.tag = VE_STT_INPUT_PCM16
        case .transportFailed(let detail):
            record.tag = VE_STT_INPUT_TRANSPORT_FAILED
            record.text = arena.text(detail)
        case .cancel:
            record.tag = VE_STT_INPUT_CANCEL
        }
        return record
    }
}

extension BridgeArena {
    fileprivate func record(_ decoded: NativeDecodeResult) -> VeRecognitionDecode {
        var record = VeRecognitionDecode()
        record.text = text(decoded.text)
        record.language = text(decoded.language)
        if let confidence = decoded.confidence {
            record.has_confidence = 1
            record.confidence = confidence
        }
        if let words = decoded.words {
            record.has_words = 1
            record.word_count = UInt64(words.count)
            record.words = copy(words.map { self.record($0) })
        }
        if let spans = decoded.textlessSpans {
            record.has_textless_spans = 1
            record.textless_span_count = UInt64(spans.count)
            record.textless_spans = copy(
                spans.map { VeRecognitionSpan(start: $0.startSeconds, end: $0.endSeconds) })
        }
        return record
    }

    private func record(_ word: NativeWord) -> VeRecognitionWord {
        var record = VeRecognitionWord()
        record.text = text(word.text)
        record.start = word.startSeconds
        if let end = word.endSeconds {
            record.has_end = 1
            record.end = end
        }
        if let confidence = word.confidence {
            record.has_confidence = 1
            record.confidence = confidence
        }
        return record
    }
}
