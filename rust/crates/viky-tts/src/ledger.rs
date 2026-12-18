use crate::failure::{Failure, FailureModule, code};
use crate::run::{AdapterId, Effect, EndReason, RequestId, RunId, SpeechEvent, SpeechTiming};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct UnfinishedSynthesis {
    pub(crate) run: RunId,
    pub(crate) adapter: AdapterId,
    pub(crate) request: RequestId,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpeechLedger {
    pub(crate) synthesis: Option<UnfinishedSynthesis>,
    pub(crate) unfinished: Vec<(RequestId, RunId)>,
    pub(crate) speaking: bool,
    pub(crate) closed: bool,
}

impl SpeechLedger {
    pub fn settle_after_panic(&self) -> Vec<Effect> {
        if self.closed {
            return Vec::new();
        }
        let failure = Failure::fatal(
            FailureModule::Session,
            code::SESSION_POISONED,
            "speech hit an internal error and cannot continue",
        );
        let mut effects = Vec::new();
        if let Some(synthesis) = &self.synthesis {
            effects.push(Effect::CancelSynthesis {
                run: synthesis.run,
                adapter: synthesis.adapter,
                request: synthesis.request.clone(),
            });
        }
        effects.extend(self.unfinished.iter().map(|(request, run)| {
            Effect::Emit(SpeechEvent::Ended {
                request: request.clone(),
                run: *run,
                reason: EndReason::Failed(failure.clone()),
                played_seconds: 0.0,
                timing: SpeechTiming::default(),
            })
        }));
        effects.push(Effect::Emit(SpeechEvent::EngineError { failure }));
        effects.push(Effect::StopOutput);
        if self.speaking {
            effects.push(Effect::Emit(SpeechEvent::SpeakingChanged {
                speaking: false,
            }));
        }
        effects.push(Effect::FinishEvents);
        effects
    }
}
