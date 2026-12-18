use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use super::encode::OwnedEffects;
use super::take::{Effect, Recognition};
use crate::abi::{
    VE_STATUS_CLOSED, VE_STATUS_INVALID_INPUT, VE_STATUS_OK, VE_STATUS_POISONED,
    VE_STATUS_STALE_HANDLE,
};

static TAKES: Mutex<Registry> = Mutex::new(Registry {
    last_handle: 0,
    slots: BTreeMap::new(),
});

struct Registry {
    last_handle: u64,
    slots: BTreeMap<u64, Arc<Mutex<Slot>>>,
}

pub(super) enum Refusal {
    InvalidInput,
    Closed,
}

pub(super) struct Slot {
    recognition: Option<Recognition>,
}

impl Slot {
    pub(super) fn new(recognition: Recognition) -> Self {
        Self {
            recognition: Some(recognition),
        }
    }

    pub(super) fn run(
        &mut self,
        step: impl FnOnce(&mut Recognition) -> Result<Vec<Effect>, Refusal>,
    ) -> (i32, OwnedEffects) {
        let Some(recognition) = self.recognition.as_mut() else {
            return refused(VE_STATUS_POISONED);
        };
        let outcome = catch_unwind(AssertUnwindSafe(|| {
            step(recognition).map(OwnedEffects::encode)
        }));
        match outcome {
            Ok(Ok(effects)) => (VE_STATUS_OK, effects),
            Ok(Err(Refusal::InvalidInput)) => refused(VE_STATUS_INVALID_INPUT),
            Ok(Err(Refusal::Closed)) => refused(VE_STATUS_CLOSED),
            Err(_) => {
                self.recognition = None;
                let settlement = OwnedEffects::encode(vec![Effect::Poisoned]);
                (VE_STATUS_POISONED, settlement)
            }
        }
    }
}

pub(super) fn insert(recognition: Recognition) -> u64 {
    let mut registry = lock(&TAKES);
    registry.last_handle += 1;
    let handle = registry.last_handle;
    let slot = Arc::new(Mutex::new(Slot::new(recognition)));
    registry.slots.insert(handle, slot);
    handle
}

pub(super) fn run(
    handle: u64,
    step: impl FnOnce(&mut Recognition) -> Result<Vec<Effect>, Refusal>,
) -> (i32, OwnedEffects) {
    let slot = lock(&TAKES).slots.get(&handle).cloned();
    match slot {
        Some(slot) => lock(&slot).run(step),
        None => refused(VE_STATUS_STALE_HANDLE),
    }
}

pub(super) fn remove(handle: u64) -> i32 {
    let removed = lock(&TAKES).slots.remove(&handle);
    if removed.is_some() {
        VE_STATUS_OK
    } else {
        VE_STATUS_STALE_HANDLE
    }
}

fn refused(status: i32) -> (i32, OwnedEffects) {
    (status, OwnedEffects::encode(Vec::new()))
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
