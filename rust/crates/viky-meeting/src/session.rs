use crate::failure::{Failure, FailureKind, FailureModule, code};
use crate::protocol::{
    Call, Completion, Effect, Epoch, Event, Input, LaneConfig, MeetingConfig, MeetingResult,
    MeetingState, Request,
};
use crate::segment::Source;
use crate::take::{Plan, Take};
use crate::timeline::Grid;

#[derive(Debug)]
pub struct MeetingSession {
    config: MeetingConfig,
    epoch: Epoch,
    take: Option<Take>,
    last_result: Option<MeetingResult>,
}

impl MeetingSession {
    pub fn new(config: MeetingConfig) -> Result<Self, Failure> {
        for (source, lane) in [
            (Source::System, Some(config.system)),
            (Source::Microphone, config.microphone),
        ] {
            validate_lane(source, lane)?;
        }
        if let Some(seconds) = config.finalization_deadline_seconds
            && !(seconds.is_finite() && seconds > 0.0)
        {
            return Err(invalid_configuration(format!(
                "finalization_deadline_seconds={seconds}, allowed a finite value above 0"
            )));
        }
        Ok(Self {
            config,
            epoch: Epoch(0),
            take: None,
            last_result: None,
        })
    }

    pub fn step(&mut self, now_seconds: f64, input: Input) -> Result<Vec<Effect>, Failure> {
        match input {
            Input::Start(request) => self.begin(now_seconds, Plan::Live(request)),
            Input::Replay(request) => {
                if request.sources.is_empty() {
                    return Err(Failure::new(
                        FailureModule::Session,
                        code::REPLAY_EMPTY,
                        "meeting replay requires at least one archive",
                    ));
                }
                self.begin(now_seconds, Plan::Replay(request))
            }
            Input::StopArchiving => Ok(self.with_take(now_seconds, Take::stop_archiving)),
            Input::Stop => Ok(self.interrupt(now_seconds, Take::stop)),
            Input::Cancel => Ok(self.interrupt(now_seconds, Take::cancel)),
            Input::Completion { epoch, completion } => {
                if epoch == self.epoch && self.take.is_some() {
                    Ok(self.with_take(now_seconds, |take| take.complete(completion)))
                } else {
                    Ok(self.release_late_capture(epoch, &completion))
                }
            }
        }
    }

    pub fn is_active(&self) -> bool {
        self.take.is_some()
    }

    pub fn ledger(&self) -> Ledger {
        Ledger {
            has_microphone: self.config.microphone.is_some(),
            active: self.take.as_ref().map(|take| ActiveTake {
                pending_call: take.pending_call(),
                duration_seconds: take.duration_seconds(),
            }),
        }
    }

    fn begin(&mut self, now_seconds: f64, plan: Plan) -> Result<Vec<Effect>, Failure> {
        if self.take.is_some() {
            return Err(Failure::new(
                FailureModule::Session,
                code::ALREADY_ACTIVE,
                "a meeting is already active",
            ));
        }
        self.epoch = Epoch(self.epoch.0 + 1);
        self.take = Some(Take::new(&self.config, self.epoch, now_seconds, &plan));
        let microphone = self.config.microphone;
        Ok(self.with_take(now_seconds, |take| take.begin(plan, microphone)))
    }

    fn interrupt(&mut self, now_seconds: f64, interruption: fn(&mut Take)) -> Vec<Effect> {
        if self.take.is_some() {
            return self.with_take(now_seconds, interruption);
        }
        let result = self.last_result.clone().unwrap_or_else(MeetingResult::idle);
        vec![Effect::Settled(Box::new(result))]
    }

    fn with_take(&mut self, now_seconds: f64, work: impl FnOnce(&mut Take)) -> Vec<Effect> {
        let Some(take) = &mut self.take else {
            return Vec::new();
        };
        take.now_seconds = now_seconds;
        work(take);
        let effects = take.take_effects();
        if let Some(result) = take.take_result() {
            self.last_result = Some(result);
            self.take = None;
        }
        effects
    }

    fn release_late_capture(&self, epoch: Epoch, completion: &Completion) -> Vec<Effect> {
        let &Completion::CaptureStarted {
            source,
            result: Ok(()),
        } = completion
        else {
            return Vec::new();
        };
        let now_owned = self
            .take
            .as_ref()
            .is_some_and(|take| take.has_requested_capture(source));
        if now_owned {
            return Vec::new();
        }
        vec![Effect::Request {
            epoch,
            request: Request::StopCapture { source },
        }]
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Ledger {
    has_microphone: bool,
    active: Option<ActiveTake>,
}

#[derive(Clone, Copy, Debug)]
struct ActiveTake {
    pending_call: Option<Call>,
    duration_seconds: f64,
}

impl Ledger {
    pub fn settle_after_panic(self) -> Vec<Effect> {
        let Some(active) = self.active else {
            return Vec::new();
        };
        let failure = Failure {
            kind: FailureKind::Fatal,
            ..Failure::new(
                FailureModule::Session,
                code::POISONED,
                "the meeting session hit an internal error and cannot continue",
            )
        };
        let mut result = MeetingResult {
            state: MeetingState::Failed,
            duration_seconds: active.duration_seconds,
            ..MeetingResult::idle()
        };
        result
            .source_failures
            .insert(Source::System, failure.clone());
        if self.has_microphone {
            result
                .source_failures
                .insert(Source::Microphone, failure.clone());
        }
        let mut effects = vec![
            Effect::Emit(Event::StateChanged(MeetingState::Failed)),
            Effect::Emit(Event::Finished(Box::new(result.clone()))),
        ];
        effects.extend(active.pending_call.map(|call| Effect::Returned {
            call,
            result: Err(failure),
        }));
        effects.push(Effect::Settled(Box::new(result)));
        effects
    }
}

fn validate_lane(source: Source, lane: Option<LaneConfig>) -> Result<(), Failure> {
    match lane {
        Some(lane) if Grid::new(lane.window_seconds).is_none() => {
            Err(invalid_configuration(format!(
                "source={source}, window_seconds={}, allowed a finite window of at least one sample",
                lane.window_seconds
            )))
        }
        _ => Ok(()),
    }
}

fn invalid_configuration(message: String) -> Failure {
    Failure::new(FailureModule::Session, code::INVALID_CONFIGURATION, message)
}
