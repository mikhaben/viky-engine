#![forbid(unsafe_code)]
#![cfg_attr(feature = "core", doc = include_str!("../README.md"))]

mod agreement;
mod blank;
mod cloud;
mod cloud_take;
#[cfg(feature = "core")]
mod core_conversions;
mod engine;
mod failure;
mod hints;
mod join;
mod json;
mod live_worker;
mod local;
mod payload;
mod realtime;
mod redact;
mod retry;
mod segments;
mod streaming;
mod text;
mod timing;
mod transcript;
mod transport;
mod vocabulary;

pub use agreement::{
    BOUNDARY_CONFIDENCE, Commit, LOW_CONFIDENCE_THRESHOLD, MIN_AGREEMENT_WORDS, WordAgreement,
};
pub use blank::{BlankRecovery, BlankVerdict, DetectorId, SpeechEvidence, classify_blank};
pub use cloud::{
    CloudRoute, CredentialHeader, Endpoint, UploadRequest, VocabularyChannel, WireDescriptor,
};
pub use cloud_take::{
    AttemptId, CloudEffect, CloudTake, CloudTakeOptions, MAX_CONCURRENT_SEGMENTS,
};
pub use engine::{LiveSttEngine, LiveTake, Pcm, SttEngine};
pub use failure::{Failure, code};
pub use hints::{
    Hints, HintsSnapshot, LanguageSupport, PromptTerms, cleaned_terms, compose_prompt, keyterms,
};
pub use join::JoinStyle;
pub use live_worker::{CancelToken, LiveWorker, PushRefusal, PushRejected};
pub use local::{
    BatchStep, BatchTake, DecodeOutcome, DecodeRequest, LocalEngine, TRAILING_SILENCE_SAMPLES,
    is_prompt_echo,
};
pub use payload::{AudioFormat, FormField, encode_pcm16, encode_wav, multipart_body};
pub use realtime::{RealtimeEffect, RealtimeTake, RealtimeTakeOptions};
pub use retry::{
    AttemptFailure, BACKOFF_SECONDS, MAX_ATTEMPTS, MAX_RETRY_AFTER_SECONDS, Replay, ends_take,
    retry_wait,
};
pub use segments::{
    DEFAULT_SEGMENT_SECONDS, GAP_MARKER_PREFIX, LONGEST_SEGMENT_SECONDS, gap_marker, is_gap_marker,
    plan_segments, time_range,
};
pub use streaming::{
    DecodeToken, HARD_MAX_COMMIT_SECONDS, PREVIEW_BUDGET_SECONDS, StreamingEffect, StreamingTake,
    StreamingTakeOptions,
};
pub use transcript::{
    Completion, LOCAL_SAMPLE_RATE, NativeDecode, NativeWord, Segment, SegmentOutcome, TimeSpan,
    TimedWord, Transcript, TranscriptState,
};
pub use transport::{AttemptOutcome, HttpResponse, parse_retry_after, upload_timeout_seconds};
pub use vocabulary::{MAX_TERMS, Seal, VocabularyCorrector};
