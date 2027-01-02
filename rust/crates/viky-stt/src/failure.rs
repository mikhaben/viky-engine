use std::borrow::Cow;
use std::error::Error;
use std::fmt;

pub mod code {
    pub const AUDIO_TOO_SHORT: &str = "stt-audio-too-short";
    pub const BAD_RESPONSE: &str = "bad-response";
    pub const CANCELLED: &str = "stt-cancelled";
    pub const INVALID_URL: &str = "stt-invalid-url";
    pub const LIVE_WORKER_FAILED: &str = "stt-live-worker-failed";
    pub const MISSING_API_KEY: &str = "missing-api-key";
    pub const MISSING_MODEL: &str = "stt-missing-model";
    pub const NETWORK: &str = "network";
    pub const PROMPT_ECHO: &str = "stt-prompt-echo";
    pub const REALTIME_FAILED: &str = "stt-realtime-failed";
    pub const REALTIME_HANDSHAKE_FAILED: &str = "stt-realtime-handshake-failed";
    pub const SAMPLE_RATE_MISMATCH: &str = "stt-sample-rate-mismatch";
    pub const SEGMENT_INDEX_OUT_OF_RANGE: &str = "stt-segment-index-out-of-range";
    pub const SUSPICIOUS_BLANK: &str = "stt-suspicious-blank";
    pub const TIMEOUT: &str = "stt-timeout";
    pub const UPLOAD_ENCODING_FAILED: &str = "stt-upload-encoding-failed";
    pub const UPLOAD_TOO_LARGE: &str = "stt-upload-too-large";
    pub const VOCABULARY_TOO_LARGE: &str = "stt-vocabulary-too-large";
}

#[derive(Debug, Clone, PartialEq)]
pub struct Failure {
    pub code: Cow<'static, str>,
    pub message: String,
    pub underlying: Option<String>,
    pub retry_after_seconds: Option<f64>,
    pub retryable: Option<bool>,
}

impl Failure {
    pub fn new(code: impl Into<Cow<'static, str>>, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
            underlying: None,
            retry_after_seconds: None,
            retryable: None,
        }
    }

    pub fn with_underlying(mut self, underlying: Option<String>) -> Self {
        self.underlying = underlying;
        self
    }

    pub fn http_status(&self) -> Option<u16> {
        self.code.strip_prefix("http-")?.parse().ok()
    }

    pub(crate) fn sample_rate_mismatch(engine: &str, required: f64, actual: f64) -> Self {
        Self::new(
            code::SAMPLE_RATE_MISMATCH,
            format!(
                "{engine} requires {required} Hz audio; this take is at {actual} Hz. \
                 Resample before transcribing."
            ),
        )
    }

    pub(crate) fn unexpected_cancellation(source: &str) -> Self {
        Self::new(
            code::CANCELLED,
            format!("{source} cancelled the request although this take was still active"),
        )
    }
}

impl fmt::Display for Failure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl Error for Failure {}
