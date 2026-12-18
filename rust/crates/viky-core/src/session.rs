use crate::audio::{ChunkStats, HostTime};
use crate::event::{
    CancelReason, DeviceEvent, EngineEvent, PolicyVerdict, SessionState, Stage, Transcript,
    TranscriptState, TurnId, TurnOrigin,
};
use crate::failure::{EngineFailure, FailureKind, ModuleKind};
use crate::ledger::Ledger;
use crate::policy::SessionPolicy;
use crate::turn::{Phase, Recognition, RecognitionEnd, Turn};

const MAX_TIMER_SECONDS: f64 = 100_000_000.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct OperationId(pub u64);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SttMode {
    Batch,
    Streaming,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Capabilities {
    pub audio_input: bool,
    pub audio_output: bool,
    pub stt: Option<SttMode>,
    pub tts: bool,
}

impl Capabilities {
    fn missing_for_speech(self) -> Option<ModuleKind> {
        if !self.tts {
            Some(ModuleKind::Tts)
        } else if !self.audio_output {
            Some(ModuleKind::AudioOutput)
        } else {
            None
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Input {
    pub at: HostTime,
    pub kind: InputKind,
}

#[derive(Clone, Debug, PartialEq)]
pub enum InputKind {
    Configure(SessionPolicy),
    StartTurn {
        origin: TurnOrigin,
        transcribe: bool,
    },
    StopTurn,
    CancelTurn {
        reason: CancelReason,
    },
    Speak,
    SelectInputDevice,
    PushAudio,
    Shutdown,
    PushRejected,
    CaptureFailed {
        capture: OperationId,
        failure: EngineFailure,
    },
    CaptureEnded {
        capture: OperationId,
    },
    Audio {
        capture: OperationId,
        stats: ChunkStats,
    },
    SttResult {
        stt: OperationId,
        transcript: Transcript,
    },
    SttEnded {
        stt: OperationId,
    },
    SttCancelled {
        stt: OperationId,
    },
    SttFailed {
        stt: OperationId,
        failure: EngineFailure,
    },
    TimerFired {
        timer: OperationId,
    },
    SpeechFailed {
        failure: EngineFailure,
    },
    Device(DeviceEvent),
}

impl InputKind {
    fn is_command(&self) -> bool {
        match self {
            Self::Configure(_)
            | Self::StartTurn { .. }
            | Self::StopTurn
            | Self::CancelTurn { .. }
            | Self::Speak
            | Self::SelectInputDevice
            | Self::PushAudio => true,
            Self::Shutdown
            | Self::PushRejected
            | Self::CaptureFailed { .. }
            | Self::CaptureEnded { .. }
            | Self::Audio { .. }
            | Self::SttResult { .. }
            | Self::SttEnded { .. }
            | Self::SttCancelled { .. }
            | Self::SttFailed { .. }
            | Self::TimerFired { .. }
            | Self::SpeechFailed { .. }
            | Self::Device(_) => false,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    Emit(EngineEvent),
    ResetTake,
    AdmitAudio { to_take: bool, to_stt: bool },
    RetainTake { turn: TurnId },
    DiscardTake,
    StartCapture { capture: OperationId },
    StopCapture { capture: OperationId },
    BeginBatchStt { stt: OperationId },
    BeginStreamingStt { stt: OperationId },
    FinalizeStt { stt: OperationId },
    CancelStt { stt: OperationId },
    StartTimer { timer: OperationId, seconds: f64 },
    CancelTimer { timer: OperationId },
    UseAudioInput,
    UseSpeech,
    ReleaseModules,
    FinishEvents,
}

enum Outcome {
    Completed(Transcript),
    Failed(EngineFailure),
    Cancelled {
        reason: CancelReason,
        verdict: Option<PolicyVerdict>,
    },
}

impl From<Result<Transcript, EngineFailure>> for Outcome {
    fn from(result: Result<Transcript, EngineFailure>) -> Self {
        match result {
            Ok(transcript) => Self::Completed(transcript),
            Err(failure) => Self::Failed(failure),
        }
    }
}

pub struct Session {
    capabilities: Capabilities,
    policy: SessionPolicy,
    turn: Option<Turn>,
    published_state: Option<SessionState>,
    last_turn: u64,
    last_operation: u64,
    closed: bool,
}

impl Session {
    pub fn new(capabilities: Capabilities, policy: SessionPolicy) -> Result<Self, EngineFailure> {
        policy.validate()?;
        Ok(Self {
            capabilities,
            policy,
            turn: None,
            published_state: None,
            last_turn: 0,
            last_operation: 0,
            closed: false,
        })
    }

    pub fn ledger(&self) -> Ledger {
        Ledger {
            live_turn: self.turn.as_ref().map(|turn| turn.id),
            retain_take_audio: self.policy.retain_take_audio,
            closed: self.closed,
        }
    }

    pub fn step(&mut self, input: Input) -> Result<Vec<Effect>, EngineFailure> {
        let Input { at, kind } = input;
        if self.closed {
            return if kind.is_command() {
                Err(closed_session())
            } else {
                Ok(Vec::new())
            };
        }

        let mut effects = Vec::new();
        let out = &mut effects;
        match kind {
            InputKind::Configure(policy) => match policy.validate() {
                Ok(()) => {
                    self.policy = policy;
                    if self.capabilities.missing_for_speech().is_none() {
                        out.push(Effect::UseSpeech);
                    }
                }
                Err(failure) => out.push(Effect::Emit(EngineEvent::EngineError { failure })),
            },
            InputKind::StartTurn { origin, transcribe } => {
                self.start_turn(at, origin, transcribe, out);
            }
            InputKind::StopTurn => self.finish_capture(at, out),
            InputKind::CancelTurn { reason } => self.cancel_turn(at, reason, out),
            InputKind::Speak => out.push(match self.capabilities.missing_for_speech() {
                Some(module) => missing_capability(module, "speak"),
                None => Effect::UseSpeech,
            }),
            InputKind::SelectInputDevice => self.use_audio_input("audio.setInputDevice", out),
            InputKind::PushAudio => self.use_audio_input("pushAudio", out),
            InputKind::PushRejected => {
                let failure = rejected_push();
                out.push(Effect::Emit(EngineEvent::EngineError { failure }));
            }
            InputKind::Shutdown => {
                self.cancel_turn(at, CancelReason::User, out);
                out.push(Effect::ReleaseModules);
                self.publish_state(SessionState::Idle, out);
                self.close(out);
            }
            InputKind::CaptureFailed { capture, failure } => {
                self.fail_capture(at, capture, failure, out);
            }
            InputKind::CaptureEnded { capture } => {
                self.fail_capture(at, capture, ended_capture(), out);
            }
            InputKind::Audio { capture, stats } => self.admit_audio(capture, stats, out),
            InputKind::SttResult { stt, transcript } => self.accept_result(stt, transcript, out),
            InputKind::SttEnded { stt } => {
                self.end_recognition(at, stt, RecognitionEnd::Finished, out);
            }
            InputKind::SttCancelled { stt } => {
                self.end_recognition(at, stt, RecognitionEnd::CancelledByProvider, out);
            }
            InputKind::SttFailed { stt, failure } => {
                self.end_recognition(at, stt, RecognitionEnd::Failed(failure), out);
            }
            InputKind::TimerFired { timer } => self.fire_timer(at, timer, out),
            InputKind::SpeechFailed { failure } => {
                if let Some(turn) = self.turn.take() {
                    self.settle(turn, at, Outcome::Failed(failure.clone()), out);
                }
                self.fail_session(failure, out);
            }
            InputKind::Device(event) => out.push(Effect::Emit(EngineEvent::InputDevice(event))),
        }
        Ok(effects)
    }

    fn start_turn(
        &mut self,
        at: HostTime,
        origin: TurnOrigin,
        transcribe: bool,
        out: &mut Vec<Effect>,
    ) {
        if transcribe && self.capabilities.stt.is_none() {
            return out.push(missing_capability(ModuleKind::Stt, "turn.start"));
        }
        if !self.capabilities.audio_input {
            return out.push(missing_capability(ModuleKind::AudioInput, "turn.start"));
        }
        self.cancel_turn(at, CancelReason::Superseded, out);

        self.last_turn += 1;
        let id = TurnId(self.last_turn);
        let capture = self.next_operation();
        out.push(Effect::ResetTake);
        out.push(Effect::StartCapture { capture });
        let max_take = self.start_timer(self.policy.max_take_seconds, out);
        out.push(Effect::Emit(EngineEvent::TurnStarted { turn: id, origin }));
        self.publish_state(SessionState::Capturing, out);

        let mut turn = Turn::new(id, transcribe, capture, max_take, at);
        if transcribe && self.capabilities.stt == Some(SttMode::Streaming) {
            let stt = self.next_operation();
            turn.recognition = Some(Recognition::new(stt, at));
            out.push(Effect::BeginStreamingStt { stt });
        }
        self.turn = Some(turn);
    }

    fn cancel_turn(&mut self, at: HostTime, reason: CancelReason, out: &mut Vec<Effect>) {
        if let Some(turn) = self.turn.take() {
            let outcome = Outcome::Cancelled {
                reason,
                verdict: None,
            };
            self.settle(turn, at, outcome, out);
        }
    }

    fn finish_capture(&mut self, at: HostTime, out: &mut Vec<Effect>) {
        let Some(mut turn) = self.turn.take_if(|turn| turn.is_capturing()) else {
            return;
        };
        let seconds = turn.captured_seconds();
        if let Some(verdict) = self.policy.rejects_take(seconds, turn.peak()) {
            let outcome = Outcome::Cancelled {
                reason: CancelReason::Policy,
                verdict: Some(verdict),
            };
            return self.settle(turn, at, outcome, out);
        }
        if !turn.transcribe {
            let empty = Transcript::new("", TranscriptState::Final);
            return self.settle(turn, at, Outcome::Completed(empty), out);
        }
        if let Some(outcome) = turn.take_parked_outcome() {
            return self.settle(turn, at, outcome.into(), out);
        }

        out.push(Effect::StopCapture {
            capture: turn.capture,
        });
        cancel_timers(turn.phase, out);
        turn.capture_ended_at = Some(at);
        let timeout = self.start_timer(self.policy.stt_timeout_for(seconds), out);
        self.publish_state(SessionState::Transcribing, out);
        if let Some(stt) = turn.running_recognition() {
            out.push(Effect::FinalizeStt { stt });
        } else {
            let stt = self.next_operation();
            turn.recognition = Some(Recognition::new(stt, at));
            out.push(Effect::BeginBatchStt { stt });
        }
        let stall_report = self.start_timer(self.policy.stall_report_seconds, out);
        turn.phase = Phase::Transcribing {
            timeout,
            stall_report,
        };
        self.turn = Some(turn);
    }

    fn admit_audio(&mut self, capture: OperationId, stats: ChunkStats, out: &mut Vec<Effect>) {
        let Some(turn) = self.turn.as_mut() else {
            return;
        };
        if !turn.captures_with(capture) {
            return;
        }
        out.push(Effect::AdmitAudio {
            to_take: turn.recognition.is_none() || self.policy.retain_take_audio,
            to_stt: turn.running_recognition().is_some(),
        });
        if turn.measure(stats, self.policy.level_event_interval) {
            out.push(Effect::Emit(EngineEvent::AudioLevel {
                rms: stats.rms,
                peak: stats.peak,
            }));
        }
    }

    fn fail_capture(
        &mut self,
        at: HostTime,
        capture: OperationId,
        failure: EngineFailure,
        out: &mut Vec<Effect>,
    ) {
        if let Some(turn) = self.turn.take_if(|turn| turn.captures_with(capture)) {
            self.fail_turn(turn, at, failure, out);
        }
    }

    fn accept_result(&mut self, stt: OperationId, transcript: Transcript, out: &mut Vec<Effect>) {
        let Some(turn) = self.turn.as_mut() else {
            return;
        };
        if !turn.recognizes_with(stt) {
            return;
        }
        let id = turn.id;
        let partial = turn
            .recognition
            .as_mut()
            .and_then(|recognition| recognition.accept(transcript));
        if let Some(partial) = partial {
            out.push(Effect::Emit(EngineEvent::SttPartial {
                turn: id,
                text: partial.text,
                state: partial.state,
                language: partial.language,
            }));
        }
    }

    fn end_recognition(
        &mut self,
        at: HostTime,
        stt: OperationId,
        end: RecognitionEnd,
        out: &mut Vec<Effect>,
    ) {
        let Some(mut turn) = self.turn.take_if(|turn| turn.recognizes_with(stt)) else {
            return;
        };
        match turn.end_recognition(end) {
            Err(failure) if failure.kind == FailureKind::Fatal => {
                self.fail_turn(turn, at, failure, out);
            }
            outcome if turn.is_capturing() => {
                turn.park(outcome);
                self.turn = Some(turn);
            }
            outcome => self.settle(turn, at, outcome.into(), out),
        }
    }

    fn fire_timer(&mut self, at: HostTime, timer: OperationId, out: &mut Vec<Effect>) {
        let Some(mut turn) = self.turn.take() else {
            return;
        };
        match turn.phase {
            Phase::Capturing { max_take } if max_take == Some(timer) => {
                turn.phase = Phase::Capturing { max_take: None };
                self.turn = Some(turn);
                self.finish_capture(at, out);
            }
            Phase::Transcribing {
                timeout,
                stall_report,
            } if timeout == Some(timer) => {
                turn.phase = Phase::Transcribing {
                    timeout: None,
                    stall_report,
                };
                let failure = self.policy.stt_timeout_failure(turn.captured_seconds());
                self.settle(turn, at, Outcome::Failed(failure), out);
            }
            Phase::Transcribing {
                timeout,
                stall_report,
            } if stall_report == Some(timer) => {
                out.push(Effect::Emit(EngineEvent::TurnProgress {
                    turn: turn.id,
                    stage: Stage::Stt,
                    elapsed_seconds: turn.recognizing_seconds(at),
                }));
                turn.phase = Phase::Transcribing {
                    timeout,
                    stall_report: self.start_timer(self.policy.stall_report_seconds, out),
                };
                self.turn = Some(turn);
            }
            Phase::Capturing { .. } | Phase::Transcribing { .. } => self.turn = Some(turn),
        }
    }

    fn fail_turn(
        &mut self,
        turn: Turn,
        at: HostTime,
        failure: EngineFailure,
        out: &mut Vec<Effect>,
    ) {
        let fatal = (failure.kind == FailureKind::Fatal).then(|| failure.clone());
        self.settle(turn, at, Outcome::Failed(failure), out);
        if let Some(failure) = fatal {
            self.fail_session(failure, out);
        }
    }

    fn fail_session(&mut self, failure: EngineFailure, out: &mut Vec<Effect>) {
        out.push(Effect::Emit(EngineEvent::EngineError { failure }));
        self.publish_state(SessionState::Error, out);
        out.push(Effect::ReleaseModules);
        self.close(out);
    }

    fn settle(&mut self, turn: Turn, at: HostTime, outcome: Outcome, out: &mut Vec<Effect>) {
        if turn.is_capturing() {
            out.push(Effect::StopCapture {
                capture: turn.capture,
            });
        }
        cancel_timers(turn.phase, out);
        if let Some(stt) = turn.running_recognition() {
            out.push(Effect::CancelStt { stt });
        }
        out.push(if self.policy.retain_take_audio {
            Effect::RetainTake { turn: turn.id }
        } else {
            Effect::DiscardTake
        });
        let timing = turn.timing(at);
        let turn = turn.id;
        out.push(Effect::Emit(match outcome {
            Outcome::Completed(transcript) => EngineEvent::TurnCompleted {
                turn,
                transcript,
                timing,
            },
            Outcome::Failed(failure) => EngineEvent::TurnFailed {
                turn,
                failure,
                timing,
            },
            Outcome::Cancelled { reason, verdict } => EngineEvent::TurnCancelled {
                turn,
                reason,
                verdict,
            },
        }));
        self.publish_state(SessionState::Idle, out);
    }

    fn use_audio_input(&self, command: &'static str, out: &mut Vec<Effect>) {
        out.push(if self.capabilities.audio_input {
            Effect::UseAudioInput
        } else {
            missing_capability(ModuleKind::AudioInput, command)
        });
    }

    fn publish_state(&mut self, state: SessionState, out: &mut Vec<Effect>) {
        if self.published_state != Some(state) {
            self.published_state = Some(state);
            out.push(Effect::Emit(EngineEvent::SessionState(state)));
        }
    }

    fn close(&mut self, out: &mut Vec<Effect>) {
        out.push(Effect::FinishEvents);
        self.closed = true;
    }

    fn next_operation(&mut self) -> OperationId {
        self.last_operation += 1;
        OperationId(self.last_operation)
    }

    fn start_timer(&mut self, seconds: f64, out: &mut Vec<Effect>) -> Option<OperationId> {
        if seconds > 0.0 && seconds <= MAX_TIMER_SECONDS {
            let timer = self.next_operation();
            out.push(Effect::StartTimer { timer, seconds });
            Some(timer)
        } else {
            None
        }
    }
}

fn cancel_timers(phase: Phase, out: &mut Vec<Effect>) {
    let timers = match phase {
        Phase::Capturing { max_take } => [max_take, None],
        Phase::Transcribing {
            timeout,
            stall_report,
        } => [timeout, stall_report],
    };
    for timer in timers.into_iter().flatten() {
        out.push(Effect::CancelTimer { timer });
    }
}

fn missing_capability(module: ModuleKind, command: &'static str) -> Effect {
    Effect::Emit(EngineEvent::CapabilityMissing { module, command })
}

fn closed_session() -> EngineFailure {
    EngineFailure::recoverable(
        ModuleKind::Session,
        "session-closed",
        "the session has shut down and accepts no more commands",
    )
}

fn ended_capture() -> EngineFailure {
    EngineFailure::recoverable(
        ModuleKind::AudioInput,
        "capture-stream-ended",
        "the audio input stream ended while the turn was still capturing; \
         the input device went away and could not be recovered",
    )
}

fn rejected_push() -> EngineFailure {
    EngineFailure::recoverable(
        ModuleKind::AudioInput,
        "push-rejected",
        "this audio input owns real hardware and does not accept pushed samples",
    )
}
