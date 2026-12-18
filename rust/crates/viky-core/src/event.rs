use crate::failure::{EngineFailure, ModuleKind};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct TurnId(pub u64);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TurnOrigin {
    Human,
    Api,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CancelReason {
    User,
    Superseded,
    Policy,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum PolicyVerdict {
    TooShort { seconds: f64, minimum: f64 },
    TooQuiet { peak_dbfs: f64, floor_dbfs: f64 },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SessionState {
    Idle,
    Capturing,
    Transcribing,
    Error,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    Capture,
    Stt,
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct TurnTiming {
    pub capture_ms: Option<f64>,
    pub stt_ms: Option<f64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TranscriptState {
    Preview,
    Locked,
    Final,
}

#[derive(Clone, Debug, PartialEq)]
pub struct WordTiming {
    pub word: String,
    pub start: f64,
    pub end: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TranscriptSegment {
    pub index: i64,
    pub start: f64,
    pub end: f64,
    pub text: String,
    pub failure: Option<EngineFailure>,
    pub skipped_silent: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Transcript {
    pub text: String,
    pub state: TranscriptState,
    pub language: Option<String>,
    pub confidence: Option<f32>,
    pub words: Option<Vec<WordTiming>>,
    pub segments: Option<Vec<TranscriptSegment>>,
}

impl Transcript {
    pub fn new(text: impl Into<String>, state: TranscriptState) -> Self {
        Self {
            text: text.into(),
            state,
            language: None,
            confidence: None,
            words: None,
            segments: None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AudioDevice {
    pub id: String,
    pub name: String,
    pub model_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DeviceEvent {
    Lost(AudioDevice),
    DevicesChanged,
    Unknown { kind: String },
}

#[derive(Clone, Debug, PartialEq)]
pub enum EngineEvent {
    SessionState(SessionState),
    AudioLevel {
        rms: f32,
        peak: f32,
    },
    InputDevice(DeviceEvent),
    TurnStarted {
        turn: TurnId,
        origin: TurnOrigin,
    },
    SttPartial {
        turn: TurnId,
        text: String,
        state: TranscriptState,
        language: Option<String>,
    },
    TurnCompleted {
        turn: TurnId,
        transcript: Transcript,
        timing: TurnTiming,
    },
    TurnFailed {
        turn: TurnId,
        failure: EngineFailure,
        timing: TurnTiming,
    },
    TurnCancelled {
        turn: TurnId,
        reason: CancelReason,
        verdict: Option<PolicyVerdict>,
    },
    TurnProgress {
        turn: TurnId,
        stage: Stage,
        elapsed_seconds: f64,
    },
    CapabilityMissing {
        module: ModuleKind,
        command: &'static str,
    },
    EngineError {
        failure: EngineFailure,
    },
}
