mod abi;
mod audio;
mod decode;
mod encode;
mod meeting;
mod models;
mod registry;
mod speech;
mod stt;
mod tiny_asr;

use std::panic::{AssertUnwindSafe, catch_unwind};

use viky_core::{Effect, EngineEvent, Session};

use abi::{
    VE_ABI_REVISION, VE_STATUS_INCOMPATIBLE_ABI, VE_STATUS_INVALID_INPUT, VE_STATUS_OK,
    VE_STATUS_POISONED, VE_STATUS_POLICY_REJECTED, VeBatch, VeConfig, VeInput,
};
use encode::OwnedBatch;
use registry::Refusal;

const _: () = assert!(
    viky_core::SAMPLE_RATE == viky_audio::SAMPLE_RATE_HZ as f64
        && viky_core::SAMPLE_RATE == viky_stt::LOCAL_SAMPLE_RATE
        && viky_core::SAMPLE_RATE == viky_meeting::SAMPLE_RATE,
    "viky-core, viky-audio, viky-stt and viky-meeting must share one capture sample rate"
);

#[unsafe(no_mangle)]
extern "C" fn ve_abi() -> u32 {
    VE_ABI_REVISION
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_create(
    config: *const VeConfig,
    session: *mut u64,
    batch: *mut VeBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(session) || !is_usable(config) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe {
            batch.write(VeBatch::EMPTY);
            session.write(0);
        }
        if unsafe { (&raw const (*config).abi_revision).read() } != VE_ABI_REVISION {
            return VE_STATUS_INCOMPATIBLE_ABI;
        }
        let config = unsafe { &*config };
        let (Ok(capabilities), Ok(policy)) = (
            decode::capabilities(config.capabilities),
            decode::policy(&config.policy),
        ) else {
            return VE_STATUS_INVALID_INPUT;
        };
        match Session::new(capabilities, policy) {
            Ok(created) => {
                unsafe { session.write(registry::insert(created)) };
                VE_STATUS_OK
            }
            Err(failure) => {
                let rejection = vec![Effect::Emit(EngineEvent::EngineError { failure })];
                unsafe { batch.write(OwnedBatch::encode(rejection).into_raw()) };
                VE_STATUS_POLICY_REJECTED
            }
        }
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_step(session: u64, input: *const VeInput, batch: *mut VeBatch) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(input) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { batch.write(VeBatch::EMPTY) };
        let (status, produced) = registry::run(session, |session| {
            let input = unsafe { decode::input(&*input) }.map_err(|_| Refusal::InvalidInput)?;
            session.step(input).map_err(|_| Refusal::Closed)
        });
        unsafe { batch.write(produced.into_raw()) };
        status
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_release(batch: *mut VeBatch) {
    contained(|| {
        if is_usable(batch) {
            unsafe { OwnedBatch::release(batch.replace(VeBatch::EMPTY)) };
        }
        VE_STATUS_OK
    });
}

#[unsafe(no_mangle)]
extern "C" fn ve_close(session: u64) -> i32 {
    contained(|| registry::remove(session))
}

fn contained(body: impl FnOnce() -> i32) -> i32 {
    catch_unwind(AssertUnwindSafe(body)).unwrap_or(VE_STATUS_POISONED)
}

fn is_usable<T>(pointer: *const T) -> bool {
    !pointer.is_null() && pointer.is_aligned()
}

#[cfg(test)]
mod tests;
