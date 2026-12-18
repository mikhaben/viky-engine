use crate::failure::{Failure, FailureModule, code};
use crate::ledger::UnfinishedSynthesis;
use crate::queue::SpeechRequest;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct HostTime {
    pub nanoseconds: u64,
}

impl HostTime {
    fn milliseconds_since(self, earlier: HostTime) -> f64 {
        self.nanoseconds.saturating_sub(earlier.nanoseconds) as f64 / 1_000_000.0
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct RequestId(pub String);

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct AdapterId(pub u64);

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct RunId(pub u64);

#[derive(Clone, Debug, PartialEq)]
pub enum EndReason {
    Finished,
    Cancelled,
    Failed(Failure),
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SpeechTiming {
    pub tts_first_chunk_ms: Option<f64>,
    pub tts_ms: Option<f64>,
    pub playback_ms: Option<f64>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum SpeechEvent {
    SpeakingChanged {
        speaking: bool,
    },
    Refused {
        request: RequestId,
        failure: Failure,
    },
    Scheduled {
        request: RequestId,
        run: RunId,
        ahead: usize,
    },
    Started {
        request: RequestId,
        run: RunId,
        voice: Option<String>,
    },
    OutputOpened {
        request: RequestId,
        run: RunId,
        sample_rate: f64,
    },
    FirstFrameRendered {
        request: RequestId,
        run: RunId,
    },
    OutputLevel {
        rms: f32,
        peak: f32,
    },
    Ended {
        request: RequestId,
        run: RunId,
        reason: EndReason,
        played_seconds: f64,
        timing: SpeechTiming,
    },
    EngineError {
        failure: Failure,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AfterFlush {
    KeepDevice,
    StopDevice,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    Emit(SpeechEvent),
    BeginSynthesis {
        run: RunId,
        request: SpeechRequest,
    },
    PullChunk {
        run: RunId,
    },
    CancelSynthesis {
        run: RunId,
        adapter: AdapterId,
        request: RequestId,
    },
    OpenOutput {
        run: RunId,
        sample_rate: f64,
    },
    EnqueueChunk {
        run: RunId,
    },
    FinishOutput {
        run: RunId,
    },
    FlushOutput {
        run: RunId,
        then: AfterFlush,
    },
    StopOutput,
    FinishEvents,
}

#[derive(Clone, Debug, PartialEq)]
pub enum RunEvent {
    ChunkReady { frames: u64, sample_rate: f64 },
    SynthesisEnded,
    SynthesisCancelled,
    SynthesisFailed(Failure),
    OutputOpened,
    OutputOpenFailed(Failure),
    ChunkEnqueued,
    EnqueueFailed(Failure),
    FirstFrameObserved,
    LevelMeasured { rms: f32, peak: f32 },
    PlaybackFinished { played_seconds: f64 },
    PlaybackFailed(Failure),
    Flushed { played_seconds: f64 },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Awaiting {
    Synthesis,
    Open,
    Enqueue,
    Finish,
}

#[derive(Debug)]
struct Closing {
    reason: EndReason,
    flushing: bool,
}

#[derive(Debug)]
pub(crate) struct Run {
    id: RunId,
    request: RequestId,
    adapter: AdapterId,
    awaiting: Awaiting,
    closing: Option<Closing>,
    began_at: HostTime,
    opened_at: Option<HostTime>,
    synthesis_ended_at: Option<HostTime>,
    level_published_at: Option<HostTime>,
    sample_rate: f64,
    rendered: bool,
    played_seconds: f64,
}

impl Run {
    pub(crate) fn begin(
        id: RunId,
        request: SpeechRequest,
        at: HostTime,
        out: &mut Vec<Effect>,
    ) -> Self {
        let run = Self {
            id,
            request: request.id.clone(),
            adapter: request.adapter,
            awaiting: Awaiting::Synthesis,
            closing: None,
            began_at: at,
            opened_at: None,
            synthesis_ended_at: None,
            level_published_at: None,
            sample_rate: 0.0,
            rendered: false,
            played_seconds: 0.0,
        };
        out.push(Effect::Emit(SpeechEvent::Started {
            request: request.id.clone(),
            run: id,
            voice: request.voice.clone(),
        }));
        out.push(Effect::BeginSynthesis { run: id, request });
        run
    }

    pub(crate) fn id(&self) -> RunId {
        self.id
    }

    pub(crate) fn request(&self) -> &RequestId {
        &self.request
    }

    pub(crate) fn is_closing(&self) -> bool {
        self.closing.is_some()
    }

    pub(crate) fn unfinished_synthesis(&self) -> Option<UnfinishedSynthesis> {
        let is_wanted = self.closing.is_none() && self.synthesis_ended_at.is_none();
        is_wanted.then(|| UnfinishedSynthesis {
            run: self.id,
            adapter: self.adapter,
            request: self.request.clone(),
        })
    }

    pub(crate) fn apply(
        &mut self,
        at: HostTime,
        event: RunEvent,
        level_interval_seconds: f64,
        out: &mut Vec<Effect>,
    ) -> Option<EndReason> {
        if let Some(closing) = self.closing.take() {
            return self.drain(closing, event, out);
        }
        match (self.awaiting, event) {
            (
                Awaiting::Synthesis,
                RunEvent::ChunkReady {
                    frames,
                    sample_rate,
                },
            ) => self.accept_chunk(frames, sample_rate, out),
            (Awaiting::Synthesis, RunEvent::SynthesisEnded) => {
                self.synthesis_ended_at = Some(at);
                if self.opened_at.is_none() {
                    return self.close(EndReason::Failed(no_utterance()), out);
                }
                self.awaiting = Awaiting::Finish;
                out.push(Effect::FinishOutput { run: self.id });
                None
            }
            (Awaiting::Synthesis, RunEvent::SynthesisCancelled) => {
                self.synthesis_ended_at = Some(at);
                self.close(EndReason::Failed(unexpected_cancellation()), out)
            }
            (Awaiting::Synthesis, RunEvent::SynthesisFailed(failure)) => {
                self.synthesis_ended_at = Some(at);
                self.close(EndReason::Failed(failure), out)
            }
            (Awaiting::Open, RunEvent::OutputOpened) => {
                self.opened_at = Some(at);
                self.awaiting = Awaiting::Enqueue;
                out.push(Effect::Emit(SpeechEvent::OutputOpened {
                    request: self.request.clone(),
                    run: self.id,
                    sample_rate: self.sample_rate,
                }));
                out.push(Effect::EnqueueChunk { run: self.id });
                None
            }
            (Awaiting::Enqueue, RunEvent::ChunkEnqueued) => {
                self.awaiting = Awaiting::Synthesis;
                out.push(Effect::PullChunk { run: self.id });
                None
            }
            (Awaiting::Finish, RunEvent::PlaybackFinished { played_seconds }) => {
                self.confirm_played(played_seconds);
                Some(EndReason::Finished)
            }
            (Awaiting::Open, RunEvent::OutputOpenFailed(failure))
            | (Awaiting::Enqueue, RunEvent::EnqueueFailed(failure))
            | (Awaiting::Finish, RunEvent::PlaybackFailed(failure)) => {
                self.awaiting = Awaiting::Synthesis;
                self.close(EndReason::Failed(failure), out)
            }
            (_, RunEvent::FirstFrameObserved) => {
                self.report_rendering(out);
                None
            }
            (_, RunEvent::LevelMeasured { rms, peak }) if self.opened_at.is_some() => {
                self.publish_level(at, rms, peak, level_interval_seconds, out);
                None
            }
            _ => None,
        }
    }

    pub(crate) fn close(&mut self, reason: EndReason, out: &mut Vec<Effect>) -> Option<EndReason> {
        if self.closing.is_some() {
            return None;
        }
        let flushing = self.opened_at.is_some();
        if flushing {
            out.push(self.flush(&reason));
        }
        self.cancel_synthesis(out);
        self.settle(Closing { reason, flushing })
    }

    pub(crate) fn abandon(&mut self, out: &mut Vec<Effect>) -> EndReason {
        match self.closing.take() {
            Some(closing) => closing.reason,
            None => {
                self.cancel_synthesis(out);
                EndReason::Cancelled
            }
        }
    }

    pub(crate) fn end(self, at: HostTime, reason: EndReason, out: &mut Vec<Effect>) {
        let timing = SpeechTiming {
            tts_first_chunk_ms: self
                .opened_at
                .map(|opened| opened.milliseconds_since(self.began_at)),
            tts_ms: Some(
                self.synthesis_ended_at
                    .unwrap_or(at)
                    .milliseconds_since(self.began_at),
            ),
            playback_ms: self.opened_at.map(|opened| at.milliseconds_since(opened)),
        };
        out.push(Effect::Emit(SpeechEvent::Ended {
            request: self.request,
            run: self.id,
            reason,
            played_seconds: self.played_seconds,
            timing,
        }));
    }

    fn accept_chunk(
        &mut self,
        frames: u64,
        sample_rate: f64,
        out: &mut Vec<Effect>,
    ) -> Option<EndReason> {
        if frames == 0 {
            out.push(Effect::PullChunk { run: self.id });
            return None;
        }
        if self.opened_at.is_some() {
            if sample_rate != self.sample_rate {
                let failure = rate_mismatch(self.sample_rate, sample_rate);
                return self.close(EndReason::Failed(failure), out);
            }
            self.awaiting = Awaiting::Enqueue;
            out.push(Effect::EnqueueChunk { run: self.id });
            return None;
        }
        if !sample_rate.is_finite() || sample_rate <= 0.0 {
            return self.close(EndReason::Failed(invalid_rate(sample_rate)), out);
        }
        self.sample_rate = sample_rate;
        self.awaiting = Awaiting::Open;
        out.push(Effect::OpenOutput {
            run: self.id,
            sample_rate,
        });
        None
    }

    fn publish_level(
        &mut self,
        at: HostTime,
        rms: f32,
        peak: f32,
        interval_seconds: f64,
        out: &mut Vec<Effect>,
    ) {
        if !rms.is_finite() || !peak.is_finite() {
            return;
        }
        let is_due = self
            .level_published_at
            .is_none_or(|published| at.milliseconds_since(published) >= interval_seconds * 1_000.0);
        if is_due {
            self.level_published_at = Some(at);
            out.push(Effect::Emit(SpeechEvent::OutputLevel { rms, peak }));
        }
    }

    fn report_rendering(&mut self, out: &mut Vec<Effect>) {
        if self.opened_at.is_some() && !self.rendered {
            self.rendered = true;
            out.push(Effect::Emit(SpeechEvent::FirstFrameRendered {
                request: self.request.clone(),
                run: self.id,
            }));
        }
    }

    fn drain(
        &mut self,
        mut closing: Closing,
        event: RunEvent,
        out: &mut Vec<Effect>,
    ) -> Option<EndReason> {
        match (self.awaiting, event) {
            (Awaiting::Open, RunEvent::OutputOpened) => {
                self.awaiting = Awaiting::Synthesis;
                closing.flushing = true;
                out.push(self.flush(&closing.reason));
            }
            (Awaiting::Finish, RunEvent::PlaybackFinished { played_seconds }) => {
                self.awaiting = Awaiting::Synthesis;
                self.confirm_played(played_seconds);
            }
            (Awaiting::Open, RunEvent::OutputOpenFailed(_))
            | (Awaiting::Enqueue, RunEvent::ChunkEnqueued | RunEvent::EnqueueFailed(_))
            | (Awaiting::Finish, RunEvent::PlaybackFailed(_)) => {
                self.awaiting = Awaiting::Synthesis;
            }
            (_, RunEvent::Flushed { played_seconds }) if closing.flushing => {
                closing.flushing = false;
                self.confirm_played(played_seconds);
            }
            (_, RunEvent::FirstFrameObserved) => self.report_rendering(out),
            _ => {}
        }
        self.settle(closing)
    }

    fn settle(&mut self, closing: Closing) -> Option<EndReason> {
        let output_busy = closing.flushing || self.awaiting != Awaiting::Synthesis;
        if output_busy {
            self.closing = Some(closing);
            None
        } else {
            Some(closing.reason)
        }
    }

    fn flush(&self, reason: &EndReason) -> Effect {
        let then = match reason {
            EndReason::Failed(_) => AfterFlush::StopDevice,
            EndReason::Finished | EndReason::Cancelled => AfterFlush::KeepDevice,
        };
        Effect::FlushOutput { run: self.id, then }
    }

    fn cancel_synthesis(&self, out: &mut Vec<Effect>) {
        if self.synthesis_ended_at.is_none() {
            out.push(Effect::CancelSynthesis {
                run: self.id,
                adapter: self.adapter,
                request: self.request.clone(),
            });
        }
    }

    fn confirm_played(&mut self, seconds: f64) {
        self.played_seconds = self.played_seconds.max(seconds);
    }
}

fn no_utterance() -> Failure {
    Failure::recoverable(
        FailureModule::AudioOutput,
        code::NO_UTTERANCE,
        "the utterance produced no audio to play",
    )
}

fn unexpected_cancellation() -> Failure {
    Failure::tts(
        code::CANCELLED,
        "the speech provider cancelled a request that was still wanted",
    )
}

fn invalid_rate(asked: f64) -> Failure {
    Failure::recoverable(
        FailureModule::AudioOutput,
        code::OUTPUT_RATE,
        format!("audio output rate must be finite and greater than zero; asked_rate={asked}"),
    )
}

fn rate_mismatch(utterance: f64, chunk: f64) -> Failure {
    Failure::recoverable(
        FailureModule::AudioOutput,
        code::OUTPUT_RATE_MISMATCH,
        format!(
            "audio output chunk rate differs from utterance rate; \
             utterance_rate={utterance}, chunk_rate={chunk}"
        ),
    )
}
