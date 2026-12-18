mod abi;
mod registry;

use std::path::Path;
use std::slice;
use std::str;

use viky_models::{Claim, InstallInterest, ModelKey, Operation, Refusal};

use crate::abi::{
    VE_ABI_REVISION, VE_STATUS_INCOMPATIBLE_ABI, VE_STATUS_INVALID_INPUT, VE_STATUS_OK,
    VE_STATUS_STALE_HANDLE, VeText,
};
use crate::{contained, is_usable};

use abi::{
    VE_MODELS_OPERATION_INSTALL, VE_MODELS_OPERATION_LEASE, VE_MODELS_OPERATION_REMOVE,
    VE_MODELS_OPERATION_UNLOAD, VeModelsKey, VeModelsReply,
};

struct InvalidInput;

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_models_create(abi_revision: u32, coordinator: *mut u64) -> i32 {
    contained(|| {
        if !is_usable(coordinator) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { coordinator.write(0) };
        if abi_revision != VE_ABI_REVISION {
            return VE_STATUS_INCOMPATIBLE_ABI;
        }
        unsafe { coordinator.write(registry::insert()) };
        VE_STATUS_OK
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_models_begin(
    coordinator: u64,
    operation: u32,
    key: *const VeModelsKey,
    reply: *mut VeModelsReply,
) -> i32 {
    contained(|| {
        if !is_usable(reply) || !is_usable(key) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { reply.write(VeModelsReply::EMPTY) };
        let key = unsafe { &*key };
        let (Ok(operation), Ok(family), Ok(variant), Ok(root)) = (
            decode_operation(operation),
            unsafe { text(&key.family) },
            unsafe { text(&key.variant) },
            unsafe { text(&key.root) },
        ) else {
            return VE_STATUS_INVALID_INPUT;
        };
        let answered = registry::run(coordinator, |models| {
            let answer = ModelKey::resolve(family, variant, Path::new(root))
                .map_err(Refusal::from)
                .and_then(|key| models.begin(operation, key));
            VeModelsReply::encode(answer)
        });
        match answered {
            Ok(answer) => {
                unsafe { reply.write(answer) };
                VE_STATUS_OK
            }
            Err(status) => status,
        }
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_models_leave(coordinator: u64, claim: u64, abandoned: *mut u32) -> i32 {
    contained(|| {
        if !is_usable(abandoned) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { abandoned.write(0) };
        match registry::run(coordinator, |models| {
            models.leave_install(Claim::from_raw(claim))
        }) {
            Ok(Ok(interest)) => {
                unsafe { abandoned.write(u32::from(interest == InstallInterest::Abandoned)) };
                VE_STATUS_OK
            }
            Ok(Err(_)) => VE_STATUS_STALE_HANDLE,
            Err(status) => status,
        }
    })
}

#[unsafe(no_mangle)]
extern "C" fn ve_models_finish(coordinator: u64, claim: u64) -> i32 {
    contained(
        || match registry::run(coordinator, |models| models.finish(Claim::from_raw(claim))) {
            Ok(Ok(())) => VE_STATUS_OK,
            Ok(Err(_)) => VE_STATUS_STALE_HANDLE,
            Err(status) => status,
        },
    )
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_models_release(reply: *mut VeModelsReply) {
    contained(|| {
        if is_usable(reply) {
            unsafe { VeModelsReply::release(reply.replace(VeModelsReply::EMPTY)) };
        }
        VE_STATUS_OK
    });
}

#[unsafe(no_mangle)]
extern "C" fn ve_models_close(coordinator: u64) -> i32 {
    contained(|| registry::remove(coordinator))
}

fn decode_operation(raw: u32) -> Result<Operation, InvalidInput> {
    match raw {
        VE_MODELS_OPERATION_LEASE => Ok(Operation::Lease),
        VE_MODELS_OPERATION_INSTALL => Ok(Operation::Install),
        VE_MODELS_OPERATION_REMOVE => Ok(Operation::Remove),
        VE_MODELS_OPERATION_UNLOAD => Ok(Operation::Unload),
        _ => Err(InvalidInput),
    }
}

unsafe fn text(raw: &VeText) -> Result<&str, InvalidInput> {
    if raw.present != 1 {
        return Err(InvalidInput);
    }
    if raw.count == 0 {
        return Ok("");
    }
    let count = usize::try_from(raw.count).map_err(|_| InvalidInput)?;
    if raw.data.is_null() || count > isize::MAX as usize {
        return Err(InvalidInput);
    }
    let bytes = unsafe { slice::from_raw_parts(raw.data, count) };
    str::from_utf8(bytes).map_err(|_| InvalidInput)
}

#[cfg(test)]
mod tests;
