use std::collections::{BTreeMap, BTreeSet};

use crate::failure::Failure;
use crate::labeller::{Audio, DiarizerShape, LabelRequest, LabelResult, OperationId};
use crate::merge::merge;
use crate::recognition::TextState;
use crate::segment::{LabelledWindow, Segment, Source, SpeakerId, SpeakerProfile, WindowIndex};
use crate::timeline::Grid;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LaneConfig {
    pub streaming: bool,
    pub window_seconds: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MeetingConfig {
    pub system: LaneConfig,
    pub microphone: Option<LaneConfig>,
    pub labels_speakers: bool,
    pub finalization_deadline_seconds: Option<f64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DeviceSelection {
    SystemDefault,
    Device {
        uid: String,
        model_id: Option<String>,
    },
}

#[derive(Clone, Debug, PartialEq)]
pub struct StartRequest {
    pub id_seed: [u8; 16],
    pub archives_audio: bool,
    pub microphone_device: DeviceSelection,
    pub known_speakers: Vec<SpeakerProfile>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ReplayRequest {
    pub id_seed: [u8; 16],
    pub sources: BTreeSet<Source>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Epoch(pub u64);

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct TimerId(pub u64);

#[derive(Clone, Debug, PartialEq)]
pub enum Input {
    Start(StartRequest),
    Replay(ReplayRequest),
    StopArchiving,
    Stop,
    Cancel,
    Completion {
        epoch: Epoch,
        completion: Completion,
    },
}

#[derive(Clone, Debug, PartialEq)]
pub enum Completion {
    RecognizerPrepared {
        source: Source,
        result: Result<(), Failure>,
    },
    CaptureStarted {
        source: Source,
        result: Result<(), Failure>,
    },
    Captured {
        source: Source,
        start_seconds: f64,
        end_seconds: f64,
        samples: Audio,
    },
    CaptureEnded {
        source: Source,
        failure: Option<Failure>,
    },
    CaptureStopped {
        source: Source,
    },
    ArchiveAppended {
        source: Source,
        result: Result<(), Failure>,
    },
    ArchiveClosed(ArchiveSummary),
    DiarizerOpened {
        source: Source,
        result: Result<DiarizerShape, Failure>,
    },
    Labelled {
        source: Source,
        operation: OperationId,
        result: Result<LabelResult, Failure>,
    },
    RecognitionConsumed {
        source: Source,
        window: WindowIndex,
        samples: usize,
    },
    Recognized {
        source: Source,
        window: WindowIndex,
        text: String,
        state: TextState,
    },
    RecognitionEnded {
        source: Source,
        window: WindowIndex,
        failure: Option<Failure>,
    },
    ArchiveInspected {
        source: Source,
        result: Result<u64, Failure>,
    },
    ArchiveRead {
        source: Source,
        start_sample: u64,
        result: Result<Audio, Failure>,
    },
    TimerFired(TimerId),
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ArchiveSummary {
    pub frame_counts: BTreeMap<Source, u64>,
    pub failures: BTreeMap<Source, Failure>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    Emit(Event),
    Request {
        epoch: Epoch,
        request: Request,
    },
    Returned {
        call: Call,
        result: Result<(), Failure>,
    },
    Settled(Box<MeetingResult>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Call {
    Start,
    Replay,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Request {
    PrepareRecognizer {
        source: Source,
    },
    OpenArchive,
    AppendArchive {
        source: Source,
        start_sample: u64,
        samples: Audio,
    },
    CloseArchive,
    OpenDiarizer {
        source: Source,
    },
    Label {
        source: Source,
        request: LabelRequest,
    },
    StartSystemCapture,
    StartMicrophoneCapture {
        device: DeviceSelection,
    },
    StopCapture {
        source: Source,
    },
    OpenRecognition {
        source: Source,
        window: WindowIndex,
    },
    FeedRecognition {
        source: Source,
        window: WindowIndex,
        samples: Audio,
    },
    FinishRecognition {
        source: Source,
        window: WindowIndex,
    },
    DecodeWindow {
        source: Source,
        window: WindowIndex,
        samples: Audio,
    },
    InspectArchive {
        source: Source,
    },
    ReadArchive {
        source: Source,
        start_sample: u64,
        sample_count: u64,
    },
    StartTimer {
        timer: TimerId,
        seconds: f64,
    },
    CancelTimer {
        timer: TimerId,
    },
    CancelRecognition {
        source: Source,
    },
    CancelLabelling {
        source: Source,
    },
    CancelArchiveRead {
        source: Source,
    },
    CancelTake,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MeetingState {
    Idle,
    Preparing,
    Recording,
    Stopping,
    Transcribing,
    Completed,
    Partial,
    Failed,
    Cancelled,
}

#[derive(Clone, Debug, PartialEq)]
pub enum SourceState {
    WaitingForSignal,
    Active,
    Failed(Failure),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LaneOutcome {
    Off,
    Captured,
    Empty,
    Truncated,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    StateChanged(MeetingState),
    SourceState(Source, SourceState),
    SourceLevel(Source, f32),
    TranscriptPreview(Source, String),
    TranscriptSegment(Segment),
    WindowLabelled(LabelledWindow),
    SpeakerRemapped {
        from: SpeakerId,
        to: SpeakerId,
        name: Option<String>,
    },
    LabellingStopped(Source, Failure),
    SourceFailed(Source, Failure),
    Finished(Box<MeetingResult>),
}

#[derive(Clone, Debug, PartialEq)]
pub struct MeetingResult {
    pub state: MeetingState,
    pub duration_seconds: f64,
    pub raw_segments: Vec<Segment>,
    pub source_failures: BTreeMap<Source, Failure>,
    pub archive_contains_frames: BTreeMap<Source, bool>,
    pub lane_outcomes: BTreeMap<Source, LaneOutcome>,
    pub labelled_windows: Vec<LabelledWindow>,
    pub labelling_complete: BTreeMap<Source, bool>,
    pub speakers: Vec<SpeakerProfile>,
}

impl MeetingResult {
    pub fn merged_segments(&self) -> Vec<Segment> {
        merge(&self.raw_segments, &self.labelled_windows, Grid::DELIVERY)
    }

    pub(crate) fn idle() -> Self {
        Self {
            state: MeetingState::Idle,
            duration_seconds: 0.0,
            raw_segments: Vec::new(),
            source_failures: BTreeMap::new(),
            archive_contains_frames: BTreeMap::new(),
            lane_outcomes: BTreeMap::new(),
            labelled_windows: Vec::new(),
            labelling_complete: BTreeMap::new(),
            speakers: Vec::new(),
        }
    }
}
