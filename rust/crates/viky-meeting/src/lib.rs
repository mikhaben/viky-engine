#![forbid(unsafe_code)]

#[cfg(feature = "core")]
mod core_conversions;
mod failure;
mod hallucination;
mod labeller;
mod merge;
mod offline;
mod pass;
mod protocol;
mod recognition;
mod seams;
mod segment;
mod session;
mod speakers;
mod take;
mod timeline;
mod turns;

pub use failure::{Failure, FailureKind, FailureModule, code};
pub use hallucination::ENERGY_FLOOR;
pub use labeller::{
    Audio, DiarizerShape, EMBEDDING_SAMPLES, LABELLER_FEED_CAPACITY_SAMPLES, LabelMode,
    LabelOutput, LabelRequest, LabelResult, LaneLabeller, MAXIMUM_PENDING_WINDOWS,
    MINIMUM_EMBEDDING_SAMPLES, OperationId,
};
pub use merge::{Transcript, merge};
pub use offline::{LabellingPlan, OfflineLabelling};
pub use pass::{Pass, PassEffect};
pub use protocol::{
    ArchiveSummary, Call, Completion, DeviceSelection, Effect, Epoch, Event, Input, LaneConfig,
    LaneOutcome, MeetingConfig, MeetingResult, MeetingState, ReplayRequest, Request, SourceState,
    StartRequest, TimerId,
};
pub use recognition::{MAXIMUM_UNSETTLED_WINDOWS, RECOGNITION_FEED_CAPACITY_SAMPLES, TextState};
pub use seams::{RepairPlan, SeamRepair};
pub use segment::{
    LabelledWindow, Segment, SegmentId, Source, SpeakerId, SpeakerProfile, WindowIndex,
};
pub use session::{Ledger, MeetingSession};
pub use speakers::{
    Activity, ActivityTracker, MAXIMUM_COSINE_DISTANCE, best_match, cosine_distance,
};
pub use timeline::{Grid, LaneTimeline, SAMPLE_RATE, TimelineError};
pub use turns::{MERGE_GAP_SECONDS, MINIMUM_TURN_SECONDS, SlotSpan, speaker_turns};
