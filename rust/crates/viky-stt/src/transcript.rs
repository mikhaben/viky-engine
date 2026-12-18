use crate::failure::Failure;

pub const LOCAL_SAMPLE_RATE: f64 = 16_000.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TranscriptState {
    Preview,
    Locked,
    Final,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Transcript {
    pub text: String,
    pub state: TranscriptState,
    pub language: Option<String>,
    pub confidence: Option<f32>,
    pub words: Option<Vec<TimedWord>>,
    pub segments: Option<Vec<Segment>>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TimedWord {
    pub text: String,
    pub start_seconds: f64,
    pub end_seconds: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Segment {
    pub index: usize,
    pub start_seconds: f64,
    pub end_seconds: f64,
    pub outcome: SegmentOutcome,
}

#[derive(Debug, Clone, PartialEq)]
pub enum SegmentOutcome {
    Transcribed {
        text: String,
        language: Option<String>,
    },
    Failed(Failure),
    SkippedSilent,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Completion {
    Transcribed(Transcript),
    Failed(Failure),
    Cancelled,
}

#[derive(Debug, Clone, PartialEq)]
pub struct NativeWord {
    pub text: String,
    pub start_seconds: f64,
    pub end_seconds: Option<f64>,
    pub confidence: Option<f32>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TimeSpan {
    pub start_seconds: f64,
    pub end_seconds: f64,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct NativeDecode {
    pub text: String,
    pub language: Option<String>,
    pub confidence: Option<f32>,
    pub words: Option<Vec<NativeWord>>,
    pub textless_spans: Option<Vec<TimeSpan>>,
}
