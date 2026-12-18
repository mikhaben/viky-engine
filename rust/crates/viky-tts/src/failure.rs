use std::borrow::Cow;
use std::error::Error;
use std::fmt;

pub mod code {
    pub const BAD_RESPONSE: &str = "bad-response";
    pub const CANCELLED: &str = "tts-cancelled";
    pub const EMPTY_AUDIO: &str = "tts-empty-audio";
    pub const EMPTY_TEXT: &str = "tts-empty-text";
    pub const INPUT_TOO_LONG: &str = "tts-input-too-long";
    pub const INVALID_VALUE: &str = "invalid-value";
    pub const MISSING_API_KEY: &str = "missing-api-key";
    pub const NO_AUDIO: &str = "tts-no-audio";
    pub const NO_UTTERANCE: &str = "audio-output-no-utterance";
    pub const NO_VOICE: &str = "tts-no-voice";
    pub const OUTPUT_RATE: &str = "audio-output-rate";
    pub const OUTPUT_RATE_MISMATCH: &str = "audio-output-rate-mismatch";
    pub const QUEUE_FULL: &str = "speech-queue-full";
    pub const REQUEST_DUPLICATE: &str = "speech-request-duplicate";
    pub const SESSION_CLOSED: &str = "session-closed";
    pub const SESSION_POISONED: &str = "session-poisoned";
    pub const UNSUPPORTED_BUFFER: &str = "tts-unsupported-buffer";
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FailureModule {
    AudioInput,
    AudioOutput,
    Stt,
    Tts,
    Aec,
    Session,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FailureKind {
    Fatal,
    Recoverable,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Failure {
    pub module: FailureModule,
    pub kind: FailureKind,
    pub code: Cow<'static, str>,
    pub message: String,
    pub underlying: Option<String>,
    pub retry_after_seconds: Option<f64>,
    pub retryable: Option<bool>,
}

impl Failure {
    pub fn recoverable(
        module: FailureModule,
        code: impl Into<Cow<'static, str>>,
        message: impl Into<String>,
    ) -> Self {
        Self::new(module, FailureKind::Recoverable, code, message)
    }

    pub fn fatal(
        module: FailureModule,
        code: impl Into<Cow<'static, str>>,
        message: impl Into<String>,
    ) -> Self {
        Self::new(module, FailureKind::Fatal, code, message)
    }

    pub(crate) fn tts(code: &'static str, message: impl Into<String>) -> Self {
        Self::recoverable(FailureModule::Tts, code, message)
    }

    fn new(
        module: FailureModule,
        kind: FailureKind,
        code: impl Into<Cow<'static, str>>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            module,
            kind,
            code: code.into(),
            message: message.into(),
            underlying: None,
            retry_after_seconds: None,
            retryable: None,
        }
    }
}

impl fmt::Display for Failure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}: {}", self.code, self.message)
    }
}

impl Error for Failure {}
