use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Unusable {
    Stale,
    Poisoned,
    InUse,
}

pub(super) struct Handles<T> {
    table: Mutex<Table<T>>,
}

struct Table<T> {
    last_handle: u64,
    slots: BTreeMap<u64, Slot<T>>,
}

type Slot<T> = Arc<Mutex<Option<T>>>;

impl<T> Handles<T> {
    pub(super) const fn new() -> Self {
        Self {
            table: Mutex::new(Table {
                last_handle: 0,
                slots: BTreeMap::new(),
            }),
        }
    }

    pub(super) fn insert(&self, value: T) -> u64 {
        let mut table = lock(&self.table);
        table.last_handle += 1;
        let handle = table.last_handle;
        let slot = Arc::new(Mutex::new(Some(value)));
        table.slots.insert(handle, slot);
        handle
    }

    pub(super) fn with<R>(
        &self,
        handle: u64,
        body: impl FnOnce(&mut T) -> R,
    ) -> Result<R, Unusable> {
        let slot = lock(&self.table).slots.get(&handle).cloned();
        let slot = slot.ok_or(Unusable::Stale)?;
        let mut value = lock(&slot);
        let live = value.as_mut().ok_or(Unusable::Poisoned)?;
        catch_unwind(AssertUnwindSafe(|| body(live))).map_err(|_| {
            *value = None;
            Unusable::Poisoned
        })
    }

    pub(super) fn remove(&self, handle: u64) -> Result<(), Unusable> {
        self.remove_when(handle, |_| true)
    }

    pub(super) fn remove_when(
        &self,
        handle: u64,
        is_idle: impl FnOnce(&T) -> bool,
    ) -> Result<(), Unusable> {
        let mut table = lock(&self.table);
        let slot = table.slots.get(&handle).ok_or(Unusable::Stale)?;
        if !lock(slot).as_ref().is_none_or(is_idle) {
            return Err(Unusable::InUse);
        }
        table.slots.remove(&handle);
        Ok(())
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
