internal import VikyBridge
import VikyEngineCore

extension TurnOrigin {
    var bridgeTag: UInt32 {
        switch self {
        case .human: VE_ORIGIN_HUMAN
        case .api: VE_ORIGIN_API
        }
    }

    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_ORIGIN_HUMAN: self = .human
        case VE_ORIGIN_API: self = .api
        default: unknownTag(bridgeTag, "turn origin")
        }
    }
}

extension CancelReason {
    var bridgeTag: UInt32 {
        switch self {
        case .user: VE_CANCEL_USER
        case .superseded: VE_CANCEL_SUPERSEDED
        case .policy: VE_CANCEL_POLICY
        }
    }

    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_CANCEL_USER: self = .user
        case VE_CANCEL_SUPERSEDED: self = .superseded
        case VE_CANCEL_POLICY: self = .policy
        default: unknownTag(bridgeTag, "cancel reason")
        }
    }
}

extension ModuleKind {
    var bridgeTag: UInt32 {
        switch self {
        case .audioInput: VE_MODULE_AUDIO_INPUT
        case .audioOutput: VE_MODULE_AUDIO_OUTPUT
        case .stt: VE_MODULE_STT
        case .tts: VE_MODULE_TTS
        case .aec: VE_MODULE_AEC
        case .session: VE_MODULE_SESSION
        }
    }

    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_MODULE_AUDIO_INPUT: self = .audioInput
        case VE_MODULE_AUDIO_OUTPUT: self = .audioOutput
        case VE_MODULE_STT: self = .stt
        case VE_MODULE_TTS: self = .tts
        case VE_MODULE_AEC: self = .aec
        case VE_MODULE_SESSION: self = .session
        default: unknownTag(bridgeTag, "module")
        }
    }
}

extension EngineFailure.Kind {
    var bridgeTag: UInt32 {
        switch self {
        case .fatal: VE_FAILURE_FATAL
        case .recoverable: VE_FAILURE_RECOVERABLE
        }
    }

    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_FAILURE_FATAL: self = .fatal
        case VE_FAILURE_RECOVERABLE: self = .recoverable
        default: unknownTag(bridgeTag, "failure kind")
        }
    }
}

extension STTResultState {
    var bridgeTag: UInt32 {
        switch self {
        case .preview: VE_TRANSCRIPT_PREVIEW
        case .locked: VE_TRANSCRIPT_LOCKED
        case .final: VE_TRANSCRIPT_FINAL
        }
    }

    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_TRANSCRIPT_PREVIEW: self = .preview
        case VE_TRANSCRIPT_LOCKED: self = .locked
        case VE_TRANSCRIPT_FINAL: self = .final
        default: unknownTag(bridgeTag, "transcript state")
        }
    }
}

extension SessionState {
    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_STATE_IDLE: self = .idle
        case VE_STATE_CAPTURING: self = .capturing
        case VE_STATE_TRANSCRIBING: self = .transcribing
        case VE_STATE_ERROR: self = .error
        default: unknownTag(bridgeTag, "session state")
        }
    }
}

extension Stage {
    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_STAGE_CAPTURE: self = .capture
        case VE_STAGE_STT: self = .stt
        default: unknownTag(bridgeTag, "stage")
        }
    }
}

package func unknownTag(_ tag: UInt32, _ vocabulary: String) -> Never {
    preconditionFailure("the Rust bridge returned an unknown \(vocabulary) tag: \(tag)")
}
