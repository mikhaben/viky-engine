use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use viky_tts::{Effect, Failure, SpeechEvent, SpeechLedger, SpeechQueue};

use super::encode::SpeechBatch;
use crate::abi::{
    VE_STATUS_INVALID_INPUT, VE_STATUS_OK, VE_STATUS_POISONED, VE_STATUS_POLICY_REJECTED,
    VE_STATUS_STALE_HANDLE,
};
use crate::decode::InvalidInput;

static QUEUES: Mutex<Registry> = Mutex::new(Registry {
    last_handle: 0,
    slots: BTreeMap::new(),
});

struct Registry {
    last_handle: u64,
    slots: BTreeMap<u64, Arc<Mutex<Slot>>>,
}

pub(crate) enum Refusal {
    InvalidInput,
    PolicyRejected(Failure),
}

impl From<InvalidInput> for Refusal {
    fn from(_: InvalidInput) -> Self {
        Self::InvalidInput
    }
}

pub(crate) struct Slot {
    queue: Option<SpeechQueue>,
    ledger: SpeechLedger,
}

impl Slot {
    pub(crate) fn new(queue: SpeechQueue) -> Self {
        Self {
            ledger: queue.ledger(),
            queue: Some(queue),
        }
    }

    pub(crate) fn run(
        &mut self,
        step: impl FnOnce(&mut SpeechQueue) -> Result<Vec<Effect>, Refusal>,
    ) -> (i32, SpeechBatch) {
        let Some(queue) = self.queue.as_mut() else {
            return (VE_STATUS_POISONED, SpeechBatch::encode(Vec::new()));
        };
        let outcome = catch_unwind(AssertUnwindSafe(|| {
            step(queue).map(|effects| (SpeechBatch::encode(effects), queue.ledger()))
        }));
        match outcome {
            Ok(Ok((batch, ledger))) => {
                self.ledger = ledger;
                (VE_STATUS_OK, batch)
            }
            Ok(Err(Refusal::InvalidInput)) => {
                (VE_STATUS_INVALID_INPUT, SpeechBatch::encode(Vec::new()))
            }
            Ok(Err(Refusal::PolicyRejected(failure))) => {
                (VE_STATUS_POLICY_REJECTED, rejection(failure))
            }
            Err(_) => {
                self.queue = None;
                let settlement = self.ledger.settle_after_panic();
                (VE_STATUS_POISONED, SpeechBatch::encode(settlement))
            }
        }
    }
}

pub(crate) fn rejection(failure: Failure) -> SpeechBatch {
    SpeechBatch::encode(vec![Effect::Emit(SpeechEvent::EngineError { failure })])
}

pub(crate) fn insert(queue: SpeechQueue) -> u64 {
    let slot = Arc::new(Mutex::new(Slot::new(queue)));
    let mut registry = lock(&QUEUES);
    registry.last_handle += 1;
    let handle = registry.last_handle;
    registry.slots.insert(handle, slot);
    handle
}

pub(crate) fn run(
    handle: u64,
    step: impl FnOnce(&mut SpeechQueue) -> Result<Vec<Effect>, Refusal>,
) -> (i32, SpeechBatch) {
    let slot = lock(&QUEUES).slots.get(&handle).cloned();
    match slot {
        Some(slot) => lock(&slot).run(step),
        None => (VE_STATUS_STALE_HANDLE, SpeechBatch::encode(Vec::new())),
    }
}

pub(crate) fn remove(handle: u64) -> i32 {
    let removed = lock(&QUEUES).slots.remove(&handle);
    if removed.is_some() {
        VE_STATUS_OK
    } else {
        VE_STATUS_STALE_HANDLE
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
