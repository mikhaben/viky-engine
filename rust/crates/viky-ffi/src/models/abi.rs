use std::ffi::c_void;
use std::ptr;

use viky_models::{Grant, Refusal};

use crate::abi::VeText;

macro_rules! models_constants {
    ($($name:ident: $kind:ty = $value:literal;)+) => {
        $(pub(super) const $name: $kind = $value;)+

        #[cfg(test)]
        pub(super) const MODELS_CONSTANTS: &[(&str, i64)] = &[$((stringify!($name), $value)),+];
    };
}

models_constants! {
    VE_MODELS_STATUS_BUSY: i32 = 64;

    VE_MODELS_OPERATION_LEASE: u32 = 1;
    VE_MODELS_OPERATION_INSTALL: u32 = 2;
    VE_MODELS_OPERATION_REMOVE: u32 = 3;
    VE_MODELS_OPERATION_UNLOAD: u32 = 4;

    VE_MODELS_OUTCOME_GRANTED: u32 = 1;
    VE_MODELS_OUTCOME_JOINED: u32 = 2;
    VE_MODELS_OUTCOME_REFUSED: u32 = 3;
}

#[repr(C)]
pub(super) struct VeModelsKey {
    pub(super) family: VeText,
    pub(super) variant: VeText,
    pub(super) root: VeText,
}

#[repr(C)]
pub(super) struct VeModelsReply {
    pub(super) outcome: u32,
    pub(super) reserved: u32,
    pub(super) claim: u64,
    pub(super) wait_for: u64,
    pub(super) code: VeText,
    pub(super) message: VeText,
    pub(super) storage: *mut c_void,
}

impl VeModelsReply {
    pub(super) const EMPTY: Self = Self {
        outcome: 0,
        reserved: 0,
        claim: 0,
        wait_for: 0,
        code: VeText::ABSENT,
        message: VeText::ABSENT,
        storage: ptr::null_mut(),
    };

    pub(super) fn encode(answer: Result<Grant, Refusal>) -> Self {
        match answer {
            Ok(grant) => Self {
                outcome: if grant.joined {
                    VE_MODELS_OUTCOME_JOINED
                } else {
                    VE_MODELS_OUTCOME_GRANTED
                },
                claim: grant.claim.raw(),
                ..Self::EMPTY
            },
            Err(refusal) => {
                let message = Box::new(refusal.failure.to_string());
                Self {
                    outcome: VE_MODELS_OUTCOME_REFUSED,
                    wait_for: refusal.wait_for.map_or(0, |claim| claim.raw()),
                    code: borrowed(refusal.failure.code()),
                    message: borrowed(&message),
                    storage: Box::into_raw(message).cast(),
                    ..Self::EMPTY
                }
            }
        }
    }

    pub(super) unsafe fn release(reply: Self) {
        if !reply.storage.is_null() {
            drop(unsafe { Box::from_raw(reply.storage.cast::<String>()) });
        }
    }
}

fn borrowed(text: &str) -> VeText {
    VeText {
        data: text.as_ptr(),
        count: text.len() as u64,
        present: 1,
        reserved: 0,
    }
}
