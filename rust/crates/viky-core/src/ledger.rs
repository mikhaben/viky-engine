use crate::event::{EngineEvent, SessionState, TurnId, TurnTiming};
use crate::failure::{EngineFailure, ModuleKind};
use crate::session::Effect;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ledger {
    pub(crate) live_turn: Option<TurnId>,
    pub(crate) retain_take_audio: bool,
    pub(crate) closed: bool,
}

impl Ledger {
    pub fn settle_after_panic(self) -> Vec<Effect> {
        if self.closed {
            return Vec::new();
        }
        let failure = EngineFailure::fatal(
            ModuleKind::Session,
            "session-poisoned",
            "the engine session hit an internal error and cannot continue",
        );
        let mut effects = Vec::new();
        if let Some(turn) = self.live_turn {
            effects.push(if self.retain_take_audio {
                Effect::RetainTake { turn }
            } else {
                Effect::DiscardTake
            });
            effects.push(Effect::Emit(EngineEvent::TurnFailed {
                turn,
                failure: failure.clone(),
                timing: TurnTiming::default(),
            }));
        }
        effects.push(Effect::Emit(EngineEvent::EngineError { failure }));
        effects.push(Effect::Emit(EngineEvent::SessionState(SessionState::Error)));
        effects.push(Effect::ReleaseModules);
        effects.push(Effect::FinishEvents);
        effects
    }
}
