use std::borrow::Cow;
use std::error::Error;
use std::fmt;

use crate::segment::Source;

pub mod code {
    pub const ALREADY_ACTIVE: &str = "meeting-already-active";
    pub const ARCHIVE_EMPTY_BLOCK: &str = "meeting-archive-empty-block";
    pub const AUDIO_OVERFLOW: &str = "meeting-audio-mailbox-overflow";
    pub const DEFERRED_ARCHIVE_STOPPED: &str = "meeting-deferred-archive-stopped";
    pub const DEFERRED_DEADLINE: &str = "meeting-deferred-finalization-deadline";
    pub const DEFERRED_EMPTY_ARCHIVE: &str = "meeting-deferred-empty-archive";
    pub const DEFERRED_NEEDS_ARCHIVE: &str = "meeting-deferred-requires-archive";
    pub const DEFERRED_NO_FINAL: &str = "meeting-deferred-no-final";
    pub const DEFERRED_PREPARE_DEADLINE: &str = "meeting-deferred-prepare-deadline";
    pub const DEFERRED_SHORT_READ: &str = "meeting-deferred-short-read";
    pub const DIARIZER_INVALID_OUTPUT: &str = "meeting-diarizer-invalid-output";
    pub const ENDED_EARLY: &str = "meeting-stt-ended-early";
    pub const INVALID_CONFIGURATION: &str = "meeting-invalid-configuration";
    pub const LABELLER_BACKLOG: &str = "meeting-labeller-backlog";
    pub const LABELLING_DEADLINE: &str = "meeting-labelling-finalization-deadline";
    pub const MICROPHONE_ENDED: &str = "meeting-microphone-capture-ended";
    pub const MIXED_MODES: &str = "meeting-stt-mixed-modes";
    pub const NO_AUDIO_FRAMES: &str = "meeting-source-no-audio-frames";
    pub const NON_CUMULATIVE: &str = "meeting-stt-noncumulative";
    pub const NO_FINAL: &str = "meeting-stt-no-final";
    pub const POISONED: &str = "session-poisoned";
    pub const REPLAY_DEADLINE: &str = "meeting-replay-finalization-deadline";
    pub const REPLAY_EMPTY: &str = "meeting-replay-empty";
    pub const REPLAY_NO_FINAL: &str = "meeting-replay-no-final";
    pub const REPLAY_READER_DEADLINE: &str = "meeting-replay-reader-deadline";
    pub const REPLAY_SHORT_READ: &str = "meeting-replay-short-read";
    pub const REPLAY_SOURCE_UNAVAILABLE: &str = "meeting-replay-source-unavailable";
    pub const SOURCE_FAILED: &str = "meeting-source-failed";
    pub const SOURCE_SILENT: &str = "meeting-source-silent";
    pub const START_CANCELLED: &str = "meeting-start-cancelled";
    pub const STT_DEADLINE: &str = "meeting-stt-finalization-deadline";
    pub const SYSTEM_ENDED: &str = "meeting-system-capture-ended";
    pub const UNKNOWN_WINDOW: &str = "meeting-stt-unknown-window";
    pub const WINDOW_BACKLOG: &str = "meeting-stt-window-backlog";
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
    pub fn new(
        module: FailureModule,
        code: impl Into<Cow<'static, str>>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            module,
            kind: FailureKind::Recoverable,
            code: code.into(),
            message: message.into(),
            underlying: None,
            retry_after_seconds: None,
            retryable: None,
        }
    }

    pub fn with_underlying(mut self, underlying: impl Into<String>) -> Self {
        self.underlying = Some(underlying.into());
        self
    }

    pub(crate) fn audio_overflow(
        module: FailureModule,
        capacity: usize,
        buffered: usize,
        asked: usize,
    ) -> Self {
        Self::new(
            module,
            code::AUDIO_OVERFLOW,
            format!(
                "max_buffered_samples={capacity}, buffered_samples={buffered}, asked_samples={asked}"
            ),
        )
    }

    fn explains_lost_text(&self) -> bool {
        matches!(self.module, FailureModule::Stt | FailureModule::Session)
    }

    fn absorb(&mut self, other: &Failure) {
        let mut detail = format!("{}: {}", other.code, other.message);
        if let Some(underlying) = &other.underlying {
            detail.push_str("; ");
            detail.push_str(underlying);
        }
        self.underlying = Some(match self.underlying.take() {
            Some(existing) => format!("{existing}; {detail}"),
            None => detail,
        });
    }
}

impl fmt::Display for Failure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}: {}", self.code, self.message)
    }
}

impl Error for Failure {}

#[derive(Debug, Default)]
pub(crate) struct LaneFailures {
    primary: Option<Failure>,
    recorded: Vec<Cow<'static, str>>,
}

impl LaneFailures {
    pub(crate) fn record(&mut self, failure: &Failure) -> bool {
        if self.recorded.contains(&failure.code) {
            return false;
        }
        self.recorded.push(failure.code.clone());
        match &mut self.primary {
            None => self.primary = Some(failure.clone()),
            Some(current) if failure.explains_lost_text() && !current.explains_lost_text() => {
                let mut promoted = failure.clone();
                promoted.absorb(current);
                *current = promoted;
            }
            Some(current) => current.absorb(failure),
        }
        true
    }

    pub(crate) fn primary(&self) -> Option<&Failure> {
        self.primary.as_ref()
    }
}

pub(crate) fn lane_failure(
    module: FailureModule,
    code: &'static str,
    source: Source,
    detail: impl fmt::Display,
) -> Failure {
    Failure::new(module, code, format!("meeting source={source}: {detail}"))
}
