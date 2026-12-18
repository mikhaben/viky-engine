use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use viky_core::{
    Capabilities, ChunkStats, Effect, EngineEvent, EngineFailure, HostTime, Input, InputKind,
    OperationId, Session, SessionPolicy, TurnId,
};

pub(crate) struct CaptureHost {
    session: Session,
    started_at: Instant,
    capture: Option<OperationId>,
    timers: BTreeMap<OperationId, Instant>,
    live_take: Vec<f32>,
    retained_take: Option<(TurnId, Vec<f32>)>,
    events: Vec<EngineEvent>,
    has_ended: bool,
}

impl CaptureHost {
    pub(crate) fn new(policy: SessionPolicy) -> Result<Self, EngineFailure> {
        let capabilities = Capabilities {
            audio_input: true,
            ..Capabilities::default()
        };
        Ok(Self {
            session: Session::new(capabilities, policy)?,
            started_at: Instant::now(),
            capture: None,
            timers: BTreeMap::new(),
            live_take: Vec::new(),
            retained_take: None,
            events: Vec::new(),
            has_ended: false,
        })
    }

    pub(crate) fn send(&mut self, command: InputKind) -> Result<(), EngineFailure> {
        self.fire_due_timers()?;
        self.step(command, &[])
    }

    pub(crate) fn capture(&mut self, samples: &[f32]) -> Result<(), EngineFailure> {
        self.fire_due_timers()?;
        let Some(capture) = self.capture else {
            return Ok(());
        };
        let stats = ChunkStats::measure(samples);
        self.step(InputKind::Audio { capture, stats }, samples)
    }

    pub(crate) fn take_audio(&self, turn: TurnId) -> Option<&[f32]> {
        self.retained_take
            .as_ref()
            .filter(|(retained, _)| *retained == turn)
            .map(|(_, samples)| samples.as_slice())
    }

    pub(crate) fn drain_events(&mut self) -> Vec<EngineEvent> {
        std::mem::take(&mut self.events)
    }

    pub(crate) fn is_released(&self) -> bool {
        self.has_ended && self.capture.is_none() && self.timers.is_empty()
    }

    fn fire_due_timers(&mut self) -> Result<(), EngineFailure> {
        let now = Instant::now();
        while let Some(timer) = self
            .timers
            .iter()
            .find(|(_, deadline)| **deadline <= now)
            .map(|(timer, _)| *timer)
        {
            self.timers.remove(&timer);
            self.step(InputKind::TimerFired { timer }, &[])?;
        }
        Ok(())
    }

    fn step(&mut self, kind: InputKind, samples: &[f32]) -> Result<(), EngineFailure> {
        let elapsed = self.started_at.elapsed().as_nanos();
        let at = HostTime {
            nanoseconds: u64::try_from(elapsed).unwrap_or(u64::MAX),
        };
        for effect in self.session.step(Input { at, kind })? {
            self.perform(effect, samples);
        }
        Ok(())
    }

    fn perform(&mut self, effect: Effect, samples: &[f32]) {
        match effect {
            Effect::Emit(event) => self.events.push(event),
            Effect::ResetTake => {
                self.live_take.clear();
                self.retained_take = None;
            }
            Effect::AdmitAudio { to_take, .. } => {
                if to_take {
                    self.live_take.extend_from_slice(samples);
                }
            }
            Effect::RetainTake { turn } => {
                self.retained_take = Some((turn, std::mem::take(&mut self.live_take)));
            }
            Effect::DiscardTake => self.live_take.clear(),
            Effect::StartCapture { capture } => self.capture = Some(capture),
            Effect::StopCapture { .. } => self.capture = None,
            Effect::StartTimer { timer, seconds } => {
                let deadline = Instant::now() + Duration::from_secs_f64(seconds);
                self.timers.insert(timer, deadline);
            }
            Effect::CancelTimer { timer } => {
                self.timers.remove(&timer);
            }
            Effect::ReleaseModules => {
                self.capture = None;
                self.timers.clear();
            }
            Effect::FinishEvents => self.has_ended = true,
            Effect::BeginBatchStt { .. }
            | Effect::BeginStreamingStt { .. }
            | Effect::FinalizeStt { .. }
            | Effect::CancelStt { .. }
            | Effect::UseAudioInput
            | Effect::UseSpeech => {
                unreachable!("a capture host declares no STT or speech and no device commands")
            }
        }
    }
}
