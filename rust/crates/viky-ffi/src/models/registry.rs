use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use viky_models::Residency;

use super::abi::VE_MODELS_STATUS_BUSY;
use crate::abi::{VE_STATUS_OK, VE_STATUS_POISONED, VE_STATUS_STALE_HANDLE};

static COORDINATORS: Mutex<Registry> = Mutex::new(Registry {
    last_handle: 0,
    slots: BTreeMap::new(),
});

type Slot = Arc<Mutex<Option<Residency>>>;

struct Registry {
    last_handle: u64,
    slots: BTreeMap<u64, Slot>,
}

pub(super) fn insert() -> u64 {
    let mut registry = lock(&COORDINATORS);
    registry.last_handle += 1;
    let handle = registry.last_handle;
    let slot = Arc::new(Mutex::new(Some(Residency::new())));
    registry.slots.insert(handle, slot);
    handle
}

pub(super) fn run<T>(handle: u64, step: impl FnOnce(&mut Residency) -> T) -> Result<T, i32> {
    let slot = lock(&COORDINATORS)
        .slots
        .get(&handle)
        .cloned()
        .ok_or(VE_STATUS_STALE_HANDLE)?;
    let mut models = lock(&slot);
    let live = models.as_mut().ok_or(VE_STATUS_POISONED)?;
    catch_unwind(AssertUnwindSafe(|| step(live))).map_err(|_| {
        *models = None;
        VE_STATUS_POISONED
    })
}

pub(super) fn remove(handle: u64) -> i32 {
    let mut registry = lock(&COORDINATORS);
    let Some(slot) = registry.slots.get(&handle) else {
        return VE_STATUS_STALE_HANDLE;
    };
    let is_busy = lock(slot).as_ref().is_some_and(|models| !models.is_idle());
    if is_busy {
        return VE_MODELS_STATUS_BUSY;
    }
    registry.slots.remove(&handle);
    VE_STATUS_OK
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
