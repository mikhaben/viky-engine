use viky_core::{EngineFailure, ModuleKind, TranscriptSegment, WordTiming};

use crate::failure::{Failure, code};
use crate::transcript::{Segment, SegmentOutcome, TimedWord, Transcript, TranscriptState};

impl From<Failure> for EngineFailure {
    fn from(failure: Failure) -> Self {
        Self {
            underlying: failure.underlying,
            retry_after_seconds: failure.retry_after_seconds,
            retryable: failure.retryable,
            ..Self::recoverable(ModuleKind::Stt, failure.code, failure.message)
        }
    }
}

impl From<TranscriptState> for viky_core::TranscriptState {
    fn from(state: TranscriptState) -> Self {
        match state {
            TranscriptState::Preview => Self::Preview,
            TranscriptState::Locked => Self::Locked,
            TranscriptState::Final => Self::Final,
        }
    }
}

impl From<TimedWord> for WordTiming {
    fn from(word: TimedWord) -> Self {
        Self {
            word: word.text,
            start: word.start_seconds,
            end: word.end_seconds,
        }
    }
}

impl TryFrom<Segment> for TranscriptSegment {
    type Error = EngineFailure;

    fn try_from(segment: Segment) -> Result<Self, EngineFailure> {
        let index = i64::try_from(segment.index).map_err(|_| {
            Failure::new(
                code::SEGMENT_INDEX_OUT_OF_RANGE,
                format!(
                    "transcript segment index {} exceeds the session limit of {}",
                    segment.index,
                    i64::MAX
                ),
            )
        })?;
        let (text, failure, skipped_silent) = match segment.outcome {
            SegmentOutcome::Transcribed { text, .. } => (text, None, false),
            SegmentOutcome::Failed(failure) => (String::new(), Some(failure.into()), false),
            SegmentOutcome::SkippedSilent => (String::new(), None, true),
        };
        Ok(Self {
            index,
            start: segment.start_seconds,
            end: segment.end_seconds,
            text,
            failure,
            skipped_silent,
        })
    }
}

impl TryFrom<Transcript> for viky_core::Transcript {
    type Error = EngineFailure;

    fn try_from(transcript: Transcript) -> Result<Self, EngineFailure> {
        Ok(Self {
            text: transcript.text,
            state: transcript.state.into(),
            language: transcript.language,
            confidence: transcript.confidence,
            words: transcript
                .words
                .map(|words| words.into_iter().map(WordTiming::from).collect()),
            segments: transcript
                .segments
                .map(|segments| {
                    segments
                        .into_iter()
                        .map(TranscriptSegment::try_from)
                        .collect()
                })
                .transpose()?,
        })
    }
}
