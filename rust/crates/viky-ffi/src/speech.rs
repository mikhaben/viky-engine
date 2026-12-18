mod abi;
mod decode;
mod encode;
mod registry;

use viky_tts::SpeechQueue;

use crate::abi::{
    VE_ABI_REVISION, VE_STATUS_INCOMPATIBLE_ABI, VE_STATUS_INVALID_INPUT, VE_STATUS_OK,
    VE_STATUS_POLICY_REJECTED,
};
use crate::decode::span;
use crate::{contained, is_usable};
use abi::{
    VeSpeechAudio, VeSpeechBatch, VeSpeechCall, VeSpeechConfig, VeSpeechInput, VeSpeechSelection,
};
use encode::SpeechBatch;

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_speech_create(
    config: *const VeSpeechConfig,
    session: *mut u64,
    batch: *mut VeSpeechBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(session) || !is_usable(config) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe {
            batch.write(VeSpeechBatch::EMPTY);
            session.write(0);
        }
        if unsafe { (&raw const (*config).abi_revision).read() } != VE_ABI_REVISION {
            return VE_STATUS_INCOMPATIBLE_ABI;
        }
        match decode::policy(unsafe { &(*config).policy }) {
            Ok(policy) => {
                unsafe { session.write(registry::insert(SpeechQueue::new(policy))) };
                VE_STATUS_OK
            }
            Err(failure) => {
                unsafe { batch.write(registry::rejection(failure).into_raw()) };
                VE_STATUS_POLICY_REJECTED
            }
        }
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_speech_step(
    session: u64,
    input: *const VeSpeechInput,
    batch: *mut VeSpeechBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(input) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { batch.write(VeSpeechBatch::EMPTY) };
        let (status, produced) = registry::run(session, |queue| {
            let input = unsafe { decode::input(&*input) }?;
            Ok(queue.step(input))
        });
        unsafe { batch.write(produced.into_raw()) };
        status
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_speech_release(batch: *mut VeSpeechBatch) {
    contained(|| {
        if is_usable(batch) {
            unsafe { SpeechBatch::release(batch.replace(VeSpeechBatch::EMPTY)) };
        }
        VE_STATUS_OK
    });
}

#[unsafe(no_mangle)]
extern "C" fn ve_speech_close(session: u64) -> i32 {
    contained(|| registry::remove(session))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_speech_plan(
    selection: *const VeSpeechSelection,
    call: *mut VeSpeechCall,
) -> i32 {
    contained(|| {
        if !is_usable(call) || !is_usable(selection) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { call.write(VeSpeechCall::EMPTY) };
        let Ok(request) = (unsafe { decode::cloud_request(&*selection) }) else {
            return VE_STATUS_INVALID_INPUT;
        };
        let planned = viky_tts::plan(&request.selection, &request.text, request.voice.as_deref());
        let status = status_of(&planned);
        unsafe { call.write(encode::call(planned)) };
        status
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_speech_release_call(call: *mut VeSpeechCall) {
    contained(|| {
        if is_usable(call) {
            unsafe { encode::release_call(call.replace(VeSpeechCall::EMPTY)) };
        }
        VE_STATUS_OK
    });
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_speech_read_audio(
    provider: u32,
    bytes: *const u8,
    count: u64,
    audio: *mut VeSpeechAudio,
) -> i32 {
    contained(|| {
        if !is_usable(audio) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { audio.write(VeSpeechAudio::EMPTY) };
        let (Ok(provider), Ok(response)) =
            (decode::provider(provider), unsafe { span(bytes, count) })
        else {
            return VE_STATUS_INVALID_INPUT;
        };
        let read = viky_tts::read_audio(provider, response);
        let status = status_of(&read);
        unsafe { audio.write(encode::audio(read)) };
        status
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_speech_release_audio(audio: *mut VeSpeechAudio) {
    contained(|| {
        if is_usable(audio) {
            unsafe { encode::release_audio(audio.replace(VeSpeechAudio::EMPTY)) };
        }
        VE_STATUS_OK
    });
}

fn status_of<Value, Failure>(outcome: &Result<Value, Failure>) -> i32 {
    if outcome.is_ok() {
        VE_STATUS_OK
    } else {
        VE_STATUS_POLICY_REJECTED
    }
}

#[cfg(test)]
mod tests;
