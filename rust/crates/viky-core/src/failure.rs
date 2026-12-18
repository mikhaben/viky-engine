use std::error::Error;
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ModuleKind {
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
pub struct EngineFailure {
    pub module: ModuleKind,
    pub kind: FailureKind,
    pub code: String,
    pub message: String,
    pub underlying: Option<String>,
    pub retry_after_seconds: Option<f64>,
    pub retryable: Option<bool>,
}

impl EngineFailure {
    pub fn recoverable(
        module: ModuleKind,
        code: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self::new(module, FailureKind::Recoverable, code, message)
    }

    pub fn fatal(module: ModuleKind, code: impl Into<String>, message: impl Into<String>) -> Self {
        Self::new(module, FailureKind::Fatal, code, message)
    }

    fn new(
        module: ModuleKind,
        kind: FailureKind,
        code: impl Into<String>,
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

impl fmt::Display for EngineFailure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}: {}", self.code, self.message)
    }
}

impl Error for EngineFailure {}
