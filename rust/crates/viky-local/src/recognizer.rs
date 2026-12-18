use std::ffi::CStr;
use std::path::{Path, PathBuf};
use std::ptr::NonNull;

use crate::asset::native_path;
use crate::bindings::{
    Api, NativeRecognizer, NativeStream, RecognitionResultHead, RecognizerConfig,
};
use crate::failure::LocalFailure;
use crate::runtime::Runtime;

pub const SAMPLE_RATE: u32 = 16_000;
pub const MINIMUM_SAMPLES: usize = 4_800;

pub(crate) const INFERENCE_THREADS: i32 = 2;

const MODEL: &str = "Parakeet";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecognizerFiles {
    pub encoder: PathBuf,
    pub decoder: PathBuf,
    pub joiner: PathBuf,
    pub tokens: PathBuf,
}

impl RecognizerFiles {
    pub fn in_directory(directory: &Path) -> Self {
        Self {
            encoder: directory.join("encoder.int8.onnx"),
            decoder: directory.join("decoder.int8.onnx"),
            joiner: directory.join("joiner.int8.onnx"),
            tokens: directory.join("tokens.txt"),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Transcription {
    pub text: String,
    pub language: Option<String>,
}

#[derive(Debug)]
pub struct Recognizer {
    api: Api,
    native: NonNull<NativeRecognizer>,
}

unsafe impl Send for Recognizer {}

impl Recognizer {
    pub fn load(runtime: &Runtime, files: &RecognizerFiles) -> Result<Self, LocalFailure> {
        let encoder = native_path("Parakeet encoder", &files.encoder)?;
        let decoder = native_path("Parakeet decoder", &files.decoder)?;
        let joiner = native_path("Parakeet joiner", &files.joiner)?;
        let tokens = native_path("Parakeet tokens", &files.tokens)?;

        let mut config = RecognizerConfig::zeroed();
        config.features.sample_rate = SAMPLE_RATE as i32;
        config.model.transducer.encoder = encoder.as_ptr();
        config.model.transducer.decoder = decoder.as_ptr();
        config.model.transducer.joiner = joiner.as_ptr();
        config.model.tokens = tokens.as_ptr();
        config.model.num_threads = INFERENCE_THREADS;
        config.model.provider = c"cpu".as_ptr();
        config.model.model_type = c"nemo_transducer".as_ptr();

        let api = runtime.api;
        let native = NonNull::new(unsafe { (api.create_recognizer)(&config) }.cast_mut())
            .ok_or_else(|| LocalFailure::ModelRejected {
                model: MODEL,
                path: files.encoder.clone(),
            })?;
        Ok(Self { api, native })
    }

    pub fn transcribe(
        &mut self,
        samples: &[f32],
        sample_rate: u32,
        trailing_silence_samples: usize,
    ) -> Result<Transcription, LocalFailure> {
        let count = checked_count(samples, sample_rate, trailing_silence_samples)?;
        let mut utterance = samples.to_vec();
        utterance.resize(samples.len() + trailing_silence_samples, 0.0);
        let stream = Stream::open(self)?;
        unsafe {
            (self.api.accept_waveform)(
                stream.native.as_ptr(),
                SAMPLE_RATE as i32,
                utterance.as_ptr(),
                count,
            );
            (self.api.decode_stream)(self.native.as_ptr(), stream.native.as_ptr());
        }
        stream.result()?.transcription()
    }
}

impl Drop for Recognizer {
    fn drop(&mut self) {
        unsafe { (self.api.destroy_recognizer)(self.native.as_ptr()) }
    }
}

fn checked_count(
    samples: &[f32],
    sample_rate: u32,
    trailing_silence_samples: usize,
) -> Result<i32, LocalFailure> {
    if sample_rate != SAMPLE_RATE {
        return Err(LocalFailure::SampleRateMismatch {
            required: SAMPLE_RATE,
            actual: sample_rate,
        });
    }
    if samples.len() < MINIMUM_SAMPLES {
        return Err(LocalFailure::AudioTooShort {
            minimum: MINIMUM_SAMPLES,
            actual: samples.len(),
        });
    }
    if let Some(index) = samples.iter().position(|sample| !sample.is_finite()) {
        return Err(LocalFailure::AudioNotFinite { index });
    }
    let total = samples.len().saturating_add(trailing_silence_samples);
    i32::try_from(total).map_err(|_| LocalFailure::AudioTooLong {
        maximum: i32::MAX as usize,
        actual: total,
    })
}

struct Stream<'recognizer> {
    api: &'recognizer Api,
    native: NonNull<NativeStream>,
}

impl<'recognizer> Stream<'recognizer> {
    fn open(recognizer: &'recognizer Recognizer) -> Result<Self, LocalFailure> {
        let native = unsafe { (recognizer.api.create_stream)(recognizer.native.as_ptr()) };
        NonNull::new(native.cast_mut())
            .map(|native| Self {
                api: &recognizer.api,
                native,
            })
            .ok_or(LocalFailure::RecognitionFailed {
                reason: "the runtime opened no stream",
            })
    }

    fn result(&self) -> Result<StreamResult<'_>, LocalFailure> {
        let native = unsafe { (self.api.stream_result)(self.native.as_ptr()) };
        NonNull::new(native.cast_mut())
            .map(|native| StreamResult {
                api: self.api,
                native,
            })
            .ok_or(LocalFailure::RecognitionFailed {
                reason: "the runtime returned no result",
            })
    }
}

impl Drop for Stream<'_> {
    fn drop(&mut self) {
        unsafe { (self.api.destroy_stream)(self.native.as_ptr()) }
    }
}

struct StreamResult<'stream> {
    api: &'stream Api,
    native: NonNull<RecognitionResultHead>,
}

impl StreamResult<'_> {
    fn transcription(&self) -> Result<Transcription, LocalFailure> {
        let head = unsafe { self.native.as_ref() };
        if head.text.is_null() {
            return Err(LocalFailure::RecognitionFailed {
                reason: "the result has no text field",
            });
        }
        let text = unsafe { CStr::from_ptr(head.text) }.to_str().map_err(|_| {
            LocalFailure::RecognitionFailed {
                reason: "the transcript is not valid UTF-8",
            }
        })?;
        let language = if head.language.is_null() {
            None
        } else {
            let language = unsafe { CStr::from_ptr(head.language) }.to_string_lossy();
            (!language.is_empty()).then(|| language.into_owned())
        };
        Ok(Transcription {
            text: text.to_owned(),
            language,
        })
    }
}

impl Drop for StreamResult<'_> {
    fn drop(&mut self) {
        unsafe { (self.api.destroy_result)(self.native.as_ptr()) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scripted_runtime::{ModelDirectory, Script, calls, scripted};

    const TRAILING_SILENCE: usize = 16_000;
    const LOADED: &str = "create_recognizer cpu nemo_transducer \
         encoder.int8.onnx decoder.int8.onnx joiner.int8.onnx tokens.txt";

    fn load(script: Script, directory: &ModelDirectory) -> Result<Recognizer, LocalFailure> {
        let files = RecognizerFiles::in_directory(directory.path());
        Recognizer::load(&scripted(script), &files)
    }

    #[test]
    fn a_decode_releases_its_result_and_stream_before_the_model() {
        let directory = ModelDirectory::parakeet();
        let mut recognizer = load(Script::default(), &directory).unwrap();
        let transcription = recognizer
            .transcribe(&[0.25; MINIMUM_SAMPLES], SAMPLE_RATE, TRAILING_SILENCE)
            .unwrap();
        drop(recognizer);

        assert_eq!(transcription.text, "ask not what");
        assert_eq!(transcription.language.as_deref(), Some("en"));
        assert_eq!(
            calls(),
            [
                LOADED,
                "create_stream",
                "accept_waveform 16000 heard=4800 silence=16000",
                "decode_stream",
                "stream_result",
                "destroy_result",
                "destroy_stream",
                "destroy_recognizer",
            ]
        );
    }

    #[test]
    fn a_failed_decode_releases_its_stream_and_keeps_the_model_usable() {
        let directory = ModelDirectory::parakeet();
        let script = Script {
            returns_result: false,
            ..Script::default()
        };
        let mut recognizer = load(script, &directory).unwrap();
        for _ in 0..2 {
            let failure = recognizer
                .transcribe(&[0.25; MINIMUM_SAMPLES], SAMPLE_RATE, 0)
                .unwrap_err();
            assert_eq!(failure.code(), "stt-local-decode-failed");
        }
        drop(recognizer);

        let calls = calls();
        let count = |name: &str| calls.iter().filter(|call| *call == name).count();
        assert_eq!(count("create_stream"), 2);
        assert_eq!(count("destroy_stream"), 2);
        assert_eq!(count("destroy_result"), 0);
        assert_eq!(count("destroy_recognizer"), 1);
    }

    #[test]
    fn a_rejected_model_is_named_and_never_destroyed() {
        let directory = ModelDirectory::parakeet();
        let script = Script {
            accepts_model: false,
            ..Script::default()
        };
        let failure = load(script, &directory).unwrap_err();
        assert!(matches!(
            failure,
            LocalFailure::ModelRejected { path, .. } if path.ends_with("encoder.int8.onnx")
        ));
        assert_eq!(calls(), [LOADED]);
    }

    #[test]
    fn a_missing_model_file_fails_by_name_before_the_runtime_sees_it() {
        let directory = ModelDirectory::parakeet();
        directory.remove("joiner.int8.onnx");
        let failure = load(Script::default(), &directory).unwrap_err();
        assert!(matches!(
            failure,
            LocalFailure::AssetMissing { path, .. } if path.ends_with("joiner.int8.onnx")
        ));
        assert!(calls().is_empty());
    }

    #[test]
    fn unusable_audio_never_reaches_the_runtime() {
        let directory = ModelDirectory::parakeet();
        let mut recognizer = load(Script::default(), &directory).unwrap();
        let mut broken = vec![0.25; MINIMUM_SAMPLES];
        broken[17] = f32::NAN;
        let cases: [(&[f32], u32, &str); 4] = [
            (&[0.25; MINIMUM_SAMPLES], 48_000, "stt-sample-rate-mismatch"),
            (
                &[0.25; MINIMUM_SAMPLES - 1],
                SAMPLE_RATE,
                "stt-audio-too-short",
            ),
            (&[], SAMPLE_RATE, "stt-audio-too-short"),
            (&broken, SAMPLE_RATE, "stt-audio-not-finite"),
        ];
        for (samples, sample_rate, code) in cases {
            let failure = recognizer
                .transcribe(samples, sample_rate, TRAILING_SILENCE)
                .unwrap_err();
            assert_eq!(failure.code(), code);
        }
        let failure = recognizer
            .transcribe(&[0.25; MINIMUM_SAMPLES], SAMPLE_RATE, i32::MAX as usize)
            .unwrap_err();
        assert_eq!(failure.code(), "stt-audio-too-long");
        assert_eq!(calls(), [LOADED]);
    }
}
