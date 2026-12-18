use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use viky_core::{Effect, Ledger, Session};

use crate::abi::{
    VE_STATUS_CLOSED, VE_STATUS_INVALID_INPUT, VE_STATUS_OK, VE_STATUS_POISONED,
    VE_STATUS_STALE_HANDLE,
};
use crate::encode::OwnedBatch;

static SESSIONS: Mutex<Registry> = Mutex::new(Registry {
    last_handle: 0,
    slots: BTreeMap::new(),
});

struct Registry {
    last_handle: u64,
    slots: BTreeMap<u64, Arc<Mutex<Slot>>>,
}

pub(crate) enum Refusal {
    InvalidInput,
    Closed,
}

pub(crate) struct Slot {
    session: Option<Session>,
    ledger: Ledger,
}

impl Slot {
    pub(crate) fn new(session: Session) -> Self {
        Self {
            ledger: session.ledger(),
            session: Some(session),
        }
    }

    pub(crate) fn run(
        &mut self,
        step: impl FnOnce(&mut Session) -> Result<Vec<Effect>, Refusal>,
    ) -> (i32, OwnedBatch) {
        let Some(session) = self.session.as_mut() else {
            return (VE_STATUS_POISONED, OwnedBatch::encode(Vec::new()));
        };
        let outcome = catch_unwind(AssertUnwindSafe(|| step(session).map(OwnedBatch::encode)));
        match outcome {
            Ok(Ok(batch)) => {
                self.ledger = session.ledger();
                (VE_STATUS_OK, batch)
            }
            Ok(Err(Refusal::InvalidInput)) => {
                (VE_STATUS_INVALID_INPUT, OwnedBatch::encode(Vec::new()))
            }
            Ok(Err(Refusal::Closed)) => (VE_STATUS_CLOSED, OwnedBatch::encode(Vec::new())),
            Err(_) => {
                self.session = None;
                let settlement = self.ledger.settle_after_panic();
                (VE_STATUS_POISONED, OwnedBatch::encode(settlement))
            }
        }
    }
}

pub(crate) fn insert(session: Session) -> u64 {
    let mut registry = lock(&SESSIONS);
    registry.last_handle += 1;
    let handle = registry.last_handle;
    let slot = Arc::new(Mutex::new(Slot::new(session)));
    registry.slots.insert(handle, slot);
    handle
}

pub(crate) fn run(
    handle: u64,
    step: impl FnOnce(&mut Session) -> Result<Vec<Effect>, Refusal>,
) -> (i32, OwnedBatch) {
    let slot = lock(&SESSIONS).slots.get(&handle).cloned();
    match slot {
        Some(slot) => lock(&slot).run(step),
        None => (VE_STATUS_STALE_HANDLE, OwnedBatch::encode(Vec::new())),
    }
}

pub(crate) fn remove(handle: u64) -> i32 {
    let removed = lock(&SESSIONS).slots.remove(&handle);
    if removed.is_some() {
        VE_STATUS_OK
    } else {
        VE_STATUS_STALE_HANDLE
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
