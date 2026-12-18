use std::collections::VecDeque;
use std::num::NonZeroUsize;

use crate::failure::{Failure, FailureKind, FailureModule, code};
use crate::ledger::SpeechLedger;
use crate::policy::SpeechPolicy;
use crate::run::{
    AdapterId, Effect, EndReason, HostTime, RequestId, Run, RunEvent, RunId, SpeechEvent,
    SpeechTiming,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SpeakMode {
    Interrupt,
    Enqueue,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpeechRequest {
    pub id: RequestId,
    pub adapter: AdapterId,
    pub text: String,
    pub voice: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Input {
    pub at: HostTime,
    pub kind: InputKind,
}

#[derive(Clone, Debug, PartialEq)]
pub enum InputKind {
    Speak {
        request: SpeechRequest,
        mode: SpeakMode,
    },
    Cancel {
        request: RequestId,
    },
    CancelAll,
    HoldForCapture,
    ReleaseCaptureHold,
    Configure(SpeechPolicy),
    Run {
        run: RunId,
        event: RunEvent,
    },
    Shutdown,
    Terminate,
}

#[derive(Debug)]
struct Waiting {
    run: RunId,
    request: SpeechRequest,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Lifecycle {
    Running,
    Draining,
    Closed,
}

#[derive(Debug)]
pub struct SpeechQueue {
    policy: SpeechPolicy,
    waiting: VecDeque<Waiting>,
    active: Option<Run>,
    held: bool,
    lifecycle: Lifecycle,
    published_speaking: bool,
    last_run: u64,
}

impl SpeechQueue {
    pub fn new(policy: SpeechPolicy) -> Self {
        Self {
            policy,
            waiting: VecDeque::new(),
            active: None,
            held: false,
            lifecycle: Lifecycle::Running,
            published_speaking: false,
            last_run: 0,
        }
    }

    pub fn step(&mut self, input: Input) -> Vec<Effect> {
        let Input { at, kind } = input;
        let mut effects = Vec::new();
        let out = &mut effects;
        match kind {
            InputKind::Speak { request, mode } => self.admit(at, request, mode, out),
            _ if self.lifecycle == Lifecycle::Closed => return effects,
            InputKind::Cancel { request } => self.cancel(at, &request, out),
            InputKind::CancelAll => self.cancel_all(at, out),
            InputKind::HoldForCapture => self.held = true,
            InputKind::ReleaseCaptureHold => self.held = false,
            InputKind::Configure(policy) => self.policy = policy,
            InputKind::Run { run, event } => self.apply(at, run, event, out),
            InputKind::Shutdown => {
                self.lifecycle = Lifecycle::Draining;
                self.cancel_all(at, out);
            }
            InputKind::Terminate => {
                self.lifecycle = Lifecycle::Draining;
                self.cancel_waiting(out);
                if let Some(mut run) = self.active.take() {
                    let reason = run.abandon(out);
                    run.end(at, reason, out);
                }
            }
        }
        self.advance(at, out);
        effects
    }

    pub fn ledger(&self) -> SpeechLedger {
        let active = self
            .active
            .iter()
            .map(|run| (run.request().clone(), run.id()));
        let waiting = self
            .waiting
            .iter()
            .map(|waiting| (waiting.request.id.clone(), waiting.run));
        SpeechLedger {
            synthesis: self.active.as_ref().and_then(Run::unfinished_synthesis),
            unfinished: active.chain(waiting).collect(),
            speaking: self.published_speaking,
            closed: self.lifecycle == Lifecycle::Closed,
        }
    }

    fn admit(
        &mut self,
        at: HostTime,
        request: SpeechRequest,
        mode: SpeakMode,
        out: &mut Vec<Effect>,
    ) {
        if let Some(failure) = self.refusal(&request.id, mode) {
            out.push(Effect::Emit(SpeechEvent::Refused {
                request: request.id,
                failure,
            }));
            return;
        }
        if mode == SpeakMode::Interrupt {
            self.cancel_all(at, out);
        }
        self.last_run += 1;
        let run = RunId(self.last_run);
        let blocked = self.held || self.has_live_run();
        out.push(Effect::Emit(SpeechEvent::Scheduled {
            request: request.id.clone(),
            run,
            ahead: self.waiting.len() + usize::from(blocked),
        }));
        self.waiting.push_back(Waiting { run, request });
    }

    fn refusal(&self, request: &RequestId, mode: SpeakMode) -> Option<Failure> {
        let limit = self.policy.queue_limit;
        if self.lifecycle != Lifecycle::Running {
            Some(closed_queue(request))
        } else if self.knows(request) {
            Some(duplicate_request(request))
        } else if mode == SpeakMode::Enqueue && self.live_requests() > limit.get() {
            Some(queue_full(limit, request))
        } else {
            None
        }
    }

    fn cancel(&mut self, at: HostTime, request: &RequestId, out: &mut Vec<Effect>) {
        if self
            .active
            .as_ref()
            .is_some_and(|run| run.request() == request)
        {
            return self.cancel_active(at, out);
        }
        let position = self
            .waiting
            .iter()
            .position(|waiting| waiting.request.id == *request);
        if let Some(waiting) = position.and_then(|position| self.waiting.remove(position)) {
            out.push(cancelled_while_waiting(waiting));
        }
    }

    fn cancel_all(&mut self, at: HostTime, out: &mut Vec<Effect>) {
        self.cancel_waiting(out);
        self.cancel_active(at, out);
    }

    fn cancel_waiting(&mut self, out: &mut Vec<Effect>) {
        out.extend(self.waiting.drain(..).map(cancelled_while_waiting));
    }

    fn cancel_active(&mut self, at: HostTime, out: &mut Vec<Effect>) {
        if let Some(run) = self.active.as_mut() {
            let ended = run.close(EndReason::Cancelled, out);
            self.end_active(at, ended, out);
        }
    }

    fn apply(&mut self, at: HostTime, id: RunId, event: RunEvent, out: &mut Vec<Effect>) {
        if let Some(run) = self.active.as_mut().filter(|run| run.id() == id) {
            let ended = run.apply(at, event, self.policy.level_interval_seconds, out);
            self.end_active(at, ended, out);
        }
    }

    fn end_active(&mut self, at: HostTime, ended: Option<EndReason>, out: &mut Vec<Effect>) {
        let Some(reason) = ended else {
            return;
        };
        let Some(run) = self.active.take() else {
            return;
        };
        let fatal = match &reason {
            EndReason::Failed(failure) if failure.kind == FailureKind::Fatal => {
                Some(failure.clone())
            }
            EndReason::Finished | EndReason::Cancelled | EndReason::Failed(_) => None,
        };
        run.end(at, reason, out);
        if let Some(failure) = fatal {
            out.push(Effect::Emit(SpeechEvent::EngineError { failure }));
            self.cancel_waiting(out);
            self.lifecycle = Lifecycle::Draining;
        }
    }

    fn advance(&mut self, at: HostTime, out: &mut Vec<Effect>) {
        if self.active.is_none() {
            match self.lifecycle {
                Lifecycle::Running if !self.held => {
                    if let Some(next) = self.waiting.pop_front() {
                        self.publish_speaking(true, out);
                        self.active = Some(Run::begin(next.run, next.request, at, out));
                    }
                }
                Lifecycle::Running | Lifecycle::Closed => {}
                Lifecycle::Draining => {
                    out.push(Effect::StopOutput);
                    self.publish_speaking(false, out);
                    out.push(Effect::FinishEvents);
                    self.lifecycle = Lifecycle::Closed;
                }
            }
        }
        self.publish_speaking(self.active.is_some(), out);
    }

    fn publish_speaking(&mut self, speaking: bool, out: &mut Vec<Effect>) {
        if self.published_speaking != speaking {
            self.published_speaking = speaking;
            out.push(Effect::Emit(SpeechEvent::SpeakingChanged { speaking }));
        }
    }

    fn knows(&self, request: &RequestId) -> bool {
        self.active
            .as_ref()
            .is_some_and(|run| run.request() == request)
            || self
                .waiting
                .iter()
                .any(|waiting| waiting.request.id == *request)
    }

    fn has_live_run(&self) -> bool {
        self.active.as_ref().is_some_and(|run| !run.is_closing())
    }

    fn live_requests(&self) -> usize {
        self.waiting.len() + usize::from(self.has_live_run())
    }
}

fn cancelled_while_waiting(waiting: Waiting) -> Effect {
    Effect::Emit(SpeechEvent::Ended {
        request: waiting.request.id,
        run: waiting.run,
        reason: EndReason::Cancelled,
        played_seconds: 0.0,
        timing: SpeechTiming::default(),
    })
}

fn duplicate_request(request: &RequestId) -> Failure {
    Failure::tts(
        code::REQUEST_DUPLICATE,
        format!("speak request '{}' is already live or queued", request.0),
    )
}

fn queue_full(limit: NonZeroUsize, request: &RequestId) -> Failure {
    Failure::tts(
        code::QUEUE_FULL,
        format!(
            "speak queue is full (limit {limit}); request '{}' refused",
            request.0
        ),
    )
}

fn closed_queue(request: &RequestId) -> Failure {
    Failure::recoverable(
        FailureModule::Session,
        code::SESSION_CLOSED,
        format!(
            "speech has shut down and accepts no more requests; request '{}' refused",
            request.0
        ),
    )
}
