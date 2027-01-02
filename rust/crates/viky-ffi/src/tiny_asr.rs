use std::collections::BTreeMap;
use std::ffi::c_void;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::{ptr, sync};

use viky_core::{EngineFailure, Transcript};
use viky_tinyasr::Runtime;

use crate::abi::*;
use crate::decode::{optional_text, required_text, span};
use crate::encode::BatchStorage;
use crate::{contained, is_usable};

static MODELS: Mutex<BTreeMap<u64, Arc<Runtime>>> = Mutex::new(BTreeMap::new());
static NEXT_MODEL: AtomicU64 = AtomicU64::new(1);

type Reply = extern "C" fn(*mut c_void, *const VeTranscript, *const VeFailure);
type Cancelled = extern "C" fn() -> bool;

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_tinyasr_open(
    path: VeText,
    output: *mut u64,
    context: *mut c_void,
    reply: Option<Reply>,
) -> i32 {
    contained(|| {
        let (Ok(path), Some(reply), true) =
            (unsafe { required_text(path) }, reply, is_usable(output))
        else {
            return VE_STATUS_INVALID_INPUT;
        };
        unsafe { output.write(0) };
        match Runtime::load(Path::new(&path)) {
            Ok(model) => {
                let handle = NEXT_MODEL.fetch_add(1, Ordering::Relaxed);
                models().insert(handle, Arc::new(model));
                unsafe { output.write(handle) };
                VE_STATUS_OK
            }
            Err(error) => deliver(context, reply, Err(error.into())),
        }
    })
}

#[repr(C)]
struct VeTinyASRRequest {
    samples: VeSamples,
    language: VeText,
    context: VeText,
    candidates: *const VeText,
    candidate_count: u64,
    terms: *const VeText,
    term_count: u64,
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_tinyasr_decode(
    handle: u64,
    input: *const VeTinyASRRequest,
    context: *mut c_void,
    reply: Option<Reply>,
    cancelled: Option<Cancelled>,
) -> i32 {
    contained(|| {
        let (Some(reply), true) = (reply, is_usable(input)) else {
            return VE_STATUS_INVALID_INPUT;
        };
        let model = models().get(&handle).cloned();
        let Some(model) = model else {
            return VE_STATUS_STALE_HANDLE;
        };
        let input = unsafe { &*input };
        let (Ok(pcm), Ok(language), Ok(prompt), Ok(candidates), Ok(terms)) = (unsafe {
            (
                span(input.samples.data, input.samples.count),
                optional_text(input.language),
                required_text(input.context),
                texts(input.candidates, input.candidate_count),
                texts(input.terms, input.term_count),
            )
        }) else {
            return VE_STATUS_INVALID_INPUT;
        };
        if candidates.is_empty() {
            return VE_STATUS_INVALID_INPUT;
        }
        let candidates: Vec<_> = candidates.iter().map(String::as_str).collect();
        let terms: Vec<_> = terms.iter().map(String::as_str).collect();
        let result = model.decode(
            pcm,
            language.as_deref(),
            &candidates,
            &prompt,
            &terms,
            &|| cancelled.is_some_and(|check| check()),
        );
        let result = result
            .map_err(EngineFailure::from)
            .and_then(Transcript::try_from);
        deliver(context, reply, result)
    })
}

unsafe fn texts(
    pointer: *const VeText,
    count: u64,
) -> Result<Vec<String>, crate::decode::InvalidInput> {
    unsafe { span(pointer, count) }?
        .iter()
        .copied()
        .map(|text| unsafe { required_text(text) })
        .collect()
}

#[unsafe(no_mangle)]
extern "C" fn ve_tinyasr_close(handle: u64) {
    contained(|| {
        let removed = models().remove(&handle);
        drop(removed);
        VE_STATUS_OK
    });
}

fn deliver(context: *mut c_void, reply: Reply, result: Result<Transcript, EngineFailure>) -> i32 {
    let mut storage = BatchStorage::default();
    match result {
        Ok(transcript) => {
            let transcript = storage.transcript(transcript);
            reply(context, &transcript, ptr::null());
            VE_STATUS_OK
        }
        Err(failure) => {
            let failure = storage.failure(failure);
            reply(context, ptr::null(), failure);
            VE_STATUS_POLICY_REJECTED
        }
    }
}

fn models() -> sync::MutexGuard<'static, BTreeMap<u64, Arc<Runtime>>> {
    MODELS.lock().unwrap_or_else(PoisonError::into_inner)
}

#[cfg(test)]
mod tests;
