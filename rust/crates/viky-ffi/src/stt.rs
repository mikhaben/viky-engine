mod abi;
mod decode;
mod encode;
mod registry;
mod take;

use viky_stt::{AudioFormat, encode_pcm16, encode_wav, multipart_body};

use crate::abi::{
    VE_ABI_REVISION, VE_STATUS_INCOMPATIBLE_ABI, VE_STATUS_INVALID_INPUT, VE_STATUS_OK,
    VE_STATUS_POLICY_REJECTED, VeSamples,
};
use crate::decode::{required_text, span};
use crate::{contained, is_usable};
use abi::{
    VeRecognitionBatch, VeRecognitionBytes, VeRecognitionConfig, VeRecognitionForm,
    VeRecognitionInput,
};
use encode::OwnedEffects;
use take::Effect;

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_stt_create(
    config: *const VeRecognitionConfig,
    take: *mut u64,
    batch: *mut VeRecognitionBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(take) || !is_usable(config) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe {
            batch.write(VeRecognitionBatch::EMPTY);
            take.write(0);
        }
        if unsafe { (&raw const (*config).abi_revision).read() } != VE_ABI_REVISION {
            return VE_STATUS_INCOMPATIBLE_ABI;
        }
        let Ok(started) = (unsafe { decode::start(&*config) }) else {
            return VE_STATUS_INVALID_INPUT;
        };
        match started {
            Ok((recognition, effects)) => {
                let recognition = recognition.started(&effects);
                let effects = OwnedEffects::encode(effects).into_raw();
                unsafe {
                    batch.write(effects);
                    take.write(registry::insert(recognition));
                }
                VE_STATUS_OK
            }
            Err(failure) => {
                let rejection = OwnedEffects::encode(vec![Effect::Rejected(failure)]);
                unsafe { batch.write(rejection.into_raw()) };
                VE_STATUS_POLICY_REJECTED
            }
        }
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_stt_step(
    take: u64,
    input: *const VeRecognitionInput,
    batch: *mut VeRecognitionBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(input) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { batch.write(VeRecognitionBatch::EMPTY) };
        let (status, produced) =
            registry::run(take, |recognition| unsafe { recognition.step(&*input) });
        unsafe { batch.write(produced.into_raw()) };
        status
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_stt_release(batch: *mut VeRecognitionBatch) {
    contained(|| {
        if is_usable(batch) {
            unsafe { OwnedEffects::release(batch.replace(VeRecognitionBatch::EMPTY)) };
        }
        VE_STATUS_OK
    });
}

#[unsafe(no_mangle)]
extern "C" fn ve_stt_close(take: u64) -> i32 {
    contained(|| registry::remove(take))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_stt_encode_audio(
    format: u32,
    samples: VeSamples,
    sample_rate: f64,
    encoded: *mut VeRecognitionBytes,
) -> i32 {
    contained(|| {
        if !is_usable(encoded) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { encoded.write(VeRecognitionBytes::EMPTY) };
        let is_valid_rate = (1.0..=f64::from(u32::MAX)).contains(&sample_rate);
        let (Ok(format), Ok(samples), true) = (
            decode::audio_format(format),
            unsafe { span(samples.data, samples.count) },
            is_valid_rate,
        ) else {
            return VE_STATUS_INVALID_INPUT;
        };
        let data = match format {
            AudioFormat::Wav => encode_wav(samples, sample_rate),
            AudioFormat::RawPcm16 => encode_pcm16(samples),
            AudioFormat::AacM4a => return VE_STATUS_INVALID_INPUT,
        };
        unsafe { encoded.write(encode::bytes(data)) };
        VE_STATUS_OK
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_stt_form_body(
    form: *const VeRecognitionForm,
    body: *mut VeRecognitionBytes,
) -> i32 {
    contained(|| {
        if !is_usable(form) || !is_usable(body) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { body.write(VeRecognitionBytes::EMPTY) };
        let form = unsafe { &*form };
        let (Ok(boundary), Ok(fields), Ok(format), Ok(audio)) = (
            unsafe { required_text(form.boundary) },
            unsafe { decode::form_fields(form) },
            decode::audio_format(form.format),
            unsafe { span(form.audio, form.audio_count) },
        ) else {
            return VE_STATUS_INVALID_INPUT;
        };
        let data = multipart_body(&boundary, &fields, format, audio);
        unsafe { body.write(encode::bytes(data)) };
        VE_STATUS_OK
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_stt_release_bytes(bytes: *mut VeRecognitionBytes) {
    contained(|| {
        if is_usable(bytes) {
            unsafe { encode::release_bytes(bytes.replace(VeRecognitionBytes::EMPTY)) };
        }
        VE_STATUS_OK
    });
}

#[cfg(test)]
mod tests;
