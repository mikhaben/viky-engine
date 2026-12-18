use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use viky_meeting::{Call, Effect, Failure, Ledger, MeetingSession, Pass, Transcript};

use super::encode::OwnedBatch;
use crate::abi::{
    VE_STATUS_INVALID_INPUT, VE_STATUS_OK, VE_STATUS_POISONED, VE_STATUS_POLICY_REJECTED,
    VE_STATUS_STALE_HANDLE,
};
use crate::decode::InvalidInput;

pub(crate) static MEETINGS: Handles<MeetingSlot> = Handles::new();
pub(crate) static TRANSCRIPTS: Handles<GuardedSlot<Transcript>> = Handles::new();
pub(crate) static PASSES: Handles<GuardedSlot<Pass>> = Handles::new();

pub(crate) struct Handles<Slot> {
    table: Mutex<Table<Slot>>,
}

struct Table<Slot> {
    last_handle: u64,
    slots: BTreeMap<u64, Arc<Mutex<Slot>>>,
}

impl<Slot> Handles<Slot> {
    const fn new() -> Self {
        Self {
            table: Mutex::new(Table {
                last_handle: 0,
                slots: BTreeMap::new(),
            }),
        }
    }

    pub(crate) fn insert(&self, slot: Slot) -> u64 {
        let mut table = lock(&self.table);
        table.last_handle += 1;
        let handle = table.last_handle;
        table.slots.insert(handle, Arc::new(Mutex::new(slot)));
        handle
    }

    pub(crate) fn run(
        &self,
        handle: u64,
        step: impl FnOnce(&mut Slot) -> (i32, OwnedBatch),
    ) -> (i32, OwnedBatch) {
        let slot = lock(&self.table).slots.get(&handle).cloned();
        match slot {
            Some(slot) => step(&mut lock(&slot)),
            None => (VE_STATUS_STALE_HANDLE, OwnedBatch::empty()),
        }
    }

    pub(crate) fn remove(&self, handle: u64) -> i32 {
        let removed = lock(&self.table).slots.remove(&handle);
        if removed.is_some() {
            VE_STATUS_OK
        } else {
            VE_STATUS_STALE_HANDLE
        }
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) enum Refusal {
    InvalidInput,
    Rejected { call: Call, failure: Failure },
}

impl From<InvalidInput> for Refusal {
    fn from(_: InvalidInput) -> Self {
        Refusal::InvalidInput
    }
}

pub(crate) struct MeetingSlot {
    session: Option<MeetingSession>,
    ledger: Ledger,
}

impl MeetingSlot {
    pub(crate) fn new(session: MeetingSession) -> Self {
        Self {
            ledger: session.ledger(),
            session: Some(session),
        }
    }

    pub(crate) fn run(
        &mut self,
        step: impl FnOnce(&mut MeetingSession) -> Result<Vec<Effect>, Refusal>,
    ) -> (i32, OwnedBatch) {
        let Some(session) = self.session.as_mut() else {
            return (VE_STATUS_POISONED, OwnedBatch::empty());
        };
        let outcome = catch_unwind(AssertUnwindSafe(|| step(session).map(OwnedBatch::effects)));
        match outcome {
            Ok(Ok(batch)) => {
                self.ledger = session.ledger();
                (VE_STATUS_OK, batch)
            }
            Ok(Err(Refusal::InvalidInput)) => (VE_STATUS_INVALID_INPUT, OwnedBatch::empty()),
            Ok(Err(Refusal::Rejected { call, failure })) => {
                (VE_STATUS_POLICY_REJECTED, rejection(call, failure))
            }
            Err(_) => {
                self.session = None;
                let settlement = self.ledger.settle_after_panic();
                (VE_STATUS_POISONED, OwnedBatch::effects(settlement))
            }
        }
    }
}

pub(crate) fn rejection(call: Call, failure: Failure) -> OwnedBatch {
    OwnedBatch::effects(vec![Effect::Returned {
        call,
        result: Err(failure),
    }])
}

pub(crate) struct GuardedSlot<State> {
    state: Option<State>,
}

impl<State> GuardedSlot<State> {
    pub(crate) fn new(state: State) -> Self {
        Self { state: Some(state) }
    }

    pub(crate) fn run(
        &mut self,
        step: impl FnOnce(&mut State) -> Result<OwnedBatch, InvalidInput>,
    ) -> (i32, OwnedBatch) {
        let Some(state) = self.state.as_mut() else {
            return (VE_STATUS_POISONED, OwnedBatch::empty());
        };
        match catch_unwind(AssertUnwindSafe(|| step(state))) {
            Ok(Ok(batch)) => (VE_STATUS_OK, batch),
            Ok(Err(InvalidInput)) => (VE_STATUS_INVALID_INPUT, OwnedBatch::empty()),
            Err(_) => {
                self.state = None;
                (VE_STATUS_POISONED, OwnedBatch::empty())
            }
        }
    }
}
