use crate::audio::{ChunkStats, HostTime, SampleClock};
use crate::event::{Transcript, TranscriptState, TurnId, TurnTiming};
use crate::failure::{EngineFailure, ModuleKind};
use crate::session::OperationId;

#[derive(Clone, Copy)]
pub(crate) enum Phase {
    Capturing {
        max_take: Option<OperationId>,
    },
    Transcribing {
        timeout: Option<OperationId>,
        stall_report: Option<OperationId>,
    },
}

pub(crate) struct Recognition {
    operation: OperationId,
    started_at: HostTime,
    running: bool,
    final_transcript: Option<Transcript>,
    parked_outcome: Option<Result<Transcript, EngineFailure>>,
}

impl Recognition {
    pub(crate) fn new(operation: OperationId, started_at: HostTime) -> Self {
        Self {
            operation,
            started_at,
            running: true,
            final_transcript: None,
            parked_outcome: None,
        }
    }

    pub(crate) fn accept(&mut self, transcript: Transcript) -> Option<Transcript> {
        match transcript.state {
            TranscriptState::Final => {
                self.final_transcript = Some(transcript);
                None
            }
            TranscriptState::Preview | TranscriptState::Locked => Some(transcript),
        }
    }
}

pub(crate) enum RecognitionEnd {
    Finished,
    CancelledByProvider,
    Failed(EngineFailure),
}

pub(crate) struct Turn {
    pub(crate) id: TurnId,
    pub(crate) transcribe: bool,
    pub(crate) capture: OperationId,
    pub(crate) phase: Phase,
    pub(crate) recognition: Option<Recognition>,
    pub(crate) capture_ended_at: Option<HostTime>,
    started_at: HostTime,
    captured: SampleClock,
    peak: f32,
    last_level: Option<SampleClock>,
}

impl Turn {
    pub(crate) fn new(
        id: TurnId,
        transcribe: bool,
        capture: OperationId,
        max_take: Option<OperationId>,
        started_at: HostTime,
    ) -> Self {
        Self {
            id,
            transcribe,
            capture,
            phase: Phase::Capturing { max_take },
            recognition: None,
            capture_ended_at: None,
            started_at,
            captured: SampleClock::default(),
            peak: 0.0,
            last_level: None,
        }
    }

    pub(crate) fn is_capturing(&self) -> bool {
        matches!(self.phase, Phase::Capturing { .. })
    }

    pub(crate) fn captures_with(&self, capture: OperationId) -> bool {
        self.is_capturing() && self.capture == capture
    }

    pub(crate) fn captured_seconds(&self) -> f64 {
        self.captured.seconds()
    }

    pub(crate) fn peak(&self) -> f32 {
        self.peak
    }

    pub(crate) fn measure(&mut self, stats: ChunkStats, level_interval: f64) -> bool {
        self.captured.advance(stats.sample_count);
        if !stats.has_valid_level() {
            return false;
        }
        self.peak = self.peak.max(stats.peak);
        let is_level_due = self
            .last_level
            .is_none_or(|last| self.captured.seconds_since(last) >= level_interval);
        if is_level_due {
            self.last_level = Some(self.captured);
        }
        is_level_due
    }

    pub(crate) fn running_recognition(&self) -> Option<OperationId> {
        self.recognition
            .as_ref()
            .filter(|recognition| recognition.running)
            .map(|recognition| recognition.operation)
    }

    pub(crate) fn recognizes_with(&self, operation: OperationId) -> bool {
        self.running_recognition() == Some(operation)
    }

    pub(crate) fn end_recognition(
        &mut self,
        end: RecognitionEnd,
    ) -> Result<Transcript, EngineFailure> {
        let transcript = self.recognition.as_mut().and_then(|recognition| {
            recognition.running = false;
            recognition.final_transcript.take()
        });
        match end {
            RecognitionEnd::Finished => transcript.ok_or_else(missing_final_transcript),
            RecognitionEnd::CancelledByProvider => Err(cancelled_by_provider()),
            RecognitionEnd::Failed(failure) => Err(failure),
        }
    }

    pub(crate) fn park(&mut self, outcome: Result<Transcript, EngineFailure>) {
        if let Some(recognition) = self.recognition.as_mut() {
            recognition.parked_outcome = Some(outcome);
        }
    }

    pub(crate) fn take_parked_outcome(&mut self) -> Option<Result<Transcript, EngineFailure>> {
        self.recognition.as_mut()?.parked_outcome.take()
    }

    pub(crate) fn recognizing_seconds(&self, at: HostTime) -> f64 {
        self.recognition
            .as_ref()
            .map_or(0.0, |recognition| at.seconds_since(recognition.started_at))
    }

    pub(crate) fn timing(&self, at: HostTime) -> TurnTiming {
        let capture_end = self.capture_ended_at.unwrap_or(at);
        TurnTiming {
            capture_ms: Some(capture_end.milliseconds_since(self.started_at)),
            stt_ms: self
                .recognition
                .as_ref()
                .map(|recognition| at.milliseconds_since(recognition.started_at)),
        }
    }
}

fn missing_final_transcript() -> EngineFailure {
    EngineFailure::recoverable(
        ModuleKind::Stt,
        "stt-no-final",
        "the STT engine finished without producing a final result; \
         every transcription must end with one",
    )
}

fn cancelled_by_provider() -> EngineFailure {
    EngineFailure::recoverable(
        ModuleKind::Stt,
        "stt-cancelled",
        "the STT engine cancelled its own work while the turn was still waiting for a result",
    )
}
