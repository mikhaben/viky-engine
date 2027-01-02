use std::fmt;
use std::path::Path;

use viky_stt::{Failure, LOCAL_SAMPLE_RATE, Pcm, code};

pub(crate) const LANGUAGE_UNSUPPORTED: &str = "stt-language-unsupported";
pub(crate) const MODEL_MISSING: &str = "stt-model-missing";

const RATE_HZ: u32 = tinyasr::SAMPLE_RATE;
const _: () = assert!(RATE_HZ as f64 == LOCAL_SAMPLE_RATE);

pub(crate) fn check_cancelled(cancelled: &dyn Fn() -> bool) -> Result<(), Failure> {
    if cancelled() {
        return Err(Failure::new(
            code::CANCELLED,
            "TinyASR transcription was cancelled",
        ));
    }
    Ok(())
}

pub(crate) fn usable(audio: Pcm<'_>) -> Result<&[f32], Failure> {
    if audio.rate_hz != RATE_HZ {
        return Err(Failure::new(
            code::SAMPLE_RATE_MISMATCH,
            format!(
                "TinyASR requires {RATE_HZ} Hz mono audio, received {} Hz; resample before transcribing",
                audio.rate_hz
            ),
        ));
    }
    if let Some(index) = audio.mono.iter().position(|sample| !sample.is_finite()) {
        return Err(Failure::new(
            "stt-audio-not-finite",
            format!(
                "TinyASR requires finite samples; sample {index} of this buffer is {}",
                audio.mono[index]
            ),
        ));
    }
    Ok(audio.mono)
}

pub(crate) fn load_failed(path: &Path, detail: impl fmt::Display) -> Failure {
    Failure::new(
        "stt-model-load-failed",
        format!("TinyASR could not load {}: {detail}", path.display()),
    )
}

pub(crate) fn detection_failed() -> Failure {
    Failure::new(
        "stt-language-detection-failed",
        "TinyASR could not identify a language in this pack. Choose a language and retry.",
    )
}
