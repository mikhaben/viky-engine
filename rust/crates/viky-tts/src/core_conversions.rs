use viky_core::{EngineFailure, ModuleKind};

use crate::failure::{Failure, FailureKind, FailureModule};
use crate::run::HostTime;

impl From<viky_core::HostTime> for HostTime {
    fn from(time: viky_core::HostTime) -> Self {
        Self {
            nanoseconds: time.nanoseconds,
        }
    }
}

impl From<FailureModule> for ModuleKind {
    fn from(module: FailureModule) -> Self {
        match module {
            FailureModule::AudioInput => Self::AudioInput,
            FailureModule::AudioOutput => Self::AudioOutput,
            FailureModule::Stt => Self::Stt,
            FailureModule::Tts => Self::Tts,
            FailureModule::Aec => Self::Aec,
            FailureModule::Session => Self::Session,
        }
    }
}

impl From<ModuleKind> for FailureModule {
    fn from(module: ModuleKind) -> Self {
        match module {
            ModuleKind::AudioInput => Self::AudioInput,
            ModuleKind::AudioOutput => Self::AudioOutput,
            ModuleKind::Stt => Self::Stt,
            ModuleKind::Tts => Self::Tts,
            ModuleKind::Aec => Self::Aec,
            ModuleKind::Session => Self::Session,
        }
    }
}

impl From<FailureKind> for viky_core::FailureKind {
    fn from(kind: FailureKind) -> Self {
        match kind {
            FailureKind::Fatal => Self::Fatal,
            FailureKind::Recoverable => Self::Recoverable,
        }
    }
}

impl From<viky_core::FailureKind> for FailureKind {
    fn from(kind: viky_core::FailureKind) -> Self {
        match kind {
            viky_core::FailureKind::Fatal => Self::Fatal,
            viky_core::FailureKind::Recoverable => Self::Recoverable,
        }
    }
}

impl From<Failure> for EngineFailure {
    fn from(failure: Failure) -> Self {
        Self {
            module: failure.module.into(),
            kind: failure.kind.into(),
            code: failure.code.into_owned(),
            message: failure.message,
            underlying: failure.underlying,
            retry_after_seconds: failure.retry_after_seconds,
            retryable: failure.retryable,
        }
    }
}

impl From<EngineFailure> for Failure {
    fn from(failure: EngineFailure) -> Self {
        Self {
            module: failure.module.into(),
            kind: failure.kind.into(),
            code: failure.code.into(),
            message: failure.message,
            underlying: failure.underlying,
            retry_after_seconds: failure.retry_after_seconds,
            retryable: failure.retryable,
        }
    }
}
