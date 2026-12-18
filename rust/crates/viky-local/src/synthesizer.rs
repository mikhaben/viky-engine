use std::ffi::CString;
use std::path::{Path, PathBuf};
use std::ptr::{self, NonNull};
use std::{fs, slice};

use crate::asset::{native_list_path, native_path, unreadable};
use crate::audio::MonoAudio;
use crate::bindings::{
    Api, GeneratedAudio, GenerationConfig, NativeSynthesizer, SynthesizerConfig,
};
use crate::failure::LocalFailure;
use crate::lexicon::Lexicon;
use crate::recognizer::INFERENCE_THREADS;
use crate::runtime::Runtime;

const MODEL: &str = "Kokoro";
const LEXICON: &str = "Kokoro lexicon";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SynthesizerFiles {
    pub model: PathBuf,
    pub voices: PathBuf,
    pub tokens: PathBuf,
    pub lexicon: PathBuf,
}

impl SynthesizerFiles {
    pub fn in_directory(directory: &Path) -> Self {
        Self {
            model: directory.join("model.onnx"),
            voices: directory.join("voices.bin"),
            tokens: directory.join("tokens.txt"),
            lexicon: directory.join("lexicon-en-us.txt"),
        }
    }
}

#[derive(Debug)]
pub struct Synthesizer {
    api: Api,
    native: NonNull<NativeSynthesizer>,
    lexicon: Lexicon,
}

unsafe impl Send for Synthesizer {}

impl Synthesizer {
    pub fn load(runtime: &Runtime, files: &SynthesizerFiles) -> Result<Self, LocalFailure> {
        let model = native_path("Kokoro model", &files.model)?;
        let voices = native_path("Kokoro voices", &files.voices)?;
        let tokens = native_path("Kokoro tokens", &files.tokens)?;
        let lexicon_path = native_list_path(LEXICON, &files.lexicon)?;
        let lexicon = fs::read_to_string(&files.lexicon)
            .map(|contents| Lexicon::parse(&contents))
            .map_err(|error| unreadable(LEXICON, &files.lexicon, error))?;
        if lexicon.is_empty() {
            return Err(LocalFailure::LexiconEmpty {
                path: files.lexicon.clone(),
            });
        }

        let mut config = SynthesizerConfig::zeroed();
        config.model.kokoro.model = model.as_ptr();
        config.model.kokoro.voices = voices.as_ptr();
        config.model.kokoro.tokens = tokens.as_ptr();
        config.model.kokoro.lexicon = lexicon_path.as_ptr();
        config.model.num_threads = INFERENCE_THREADS;
        config.model.provider = c"cpu".as_ptr();

        let api = runtime.api;
        let native = NonNull::new(unsafe { (api.create_synthesizer)(&config) }.cast_mut())
            .ok_or_else(|| LocalFailure::ModelRejected {
                model: MODEL,
                path: files.model.clone(),
            })?;
        Ok(Self {
            api,
            native,
            lexicon,
        })
    }

    pub fn speaker_count(&self) -> u32 {
        let reported = unsafe { (self.api.speaker_count)(self.native.as_ptr()) };
        u32::try_from(reported).unwrap_or(0).max(1)
    }

    pub fn synthesize(&mut self, text: &str, speaker: u32) -> Result<MonoAudio, LocalFailure> {
        let native_text = CString::new(text).map_err(|_| LocalFailure::TextContainsNul)?;
        self.lexicon.check(text)?;

        let mut config = GenerationConfig::zeroed();
        config.speaker = self.checked_speaker(speaker)?;
        let audio = unsafe {
            (self.api.generate)(
                self.native.as_ptr(),
                native_text.as_ptr(),
                &config,
                None,
                ptr::null_mut(),
            )
        };
        let speech = NonNull::new(audio.cast_mut())
            .map(|native| GeneratedSpeech {
                api: &self.api,
                native,
            })
            .ok_or(LocalFailure::SynthesisFailed {
                reason: "the runtime returned no audio",
            })?;
        speech.copied()
    }

    fn checked_speaker(&self, speaker: u32) -> Result<i32, LocalFailure> {
        let available = self.speaker_count();
        i32::try_from(speaker)
            .ok()
            .filter(|_| speaker < available)
            .ok_or(LocalFailure::UnknownSpeaker {
                requested: speaker,
                available,
            })
    }
}

impl Drop for Synthesizer {
    fn drop(&mut self) {
        unsafe { (self.api.destroy_synthesizer)(self.native.as_ptr()) }
    }
}

struct GeneratedSpeech<'synthesizer> {
    api: &'synthesizer Api,
    native: NonNull<GeneratedAudio>,
}

impl GeneratedSpeech<'_> {
    fn copied(&self) -> Result<MonoAudio, LocalFailure> {
        let unusable = |reason| LocalFailure::SynthesisFailed { reason };
        let audio = unsafe { self.native.as_ref() };
        let count = usize::try_from(audio.count).unwrap_or(0);
        if count == 0 || audio.samples.is_null() {
            return Err(unusable("the audio contains no samples"));
        }
        let sample_rate = u32::try_from(audio.sample_rate).unwrap_or(0);
        if sample_rate == 0 {
            return Err(unusable("the audio has no positive sample rate"));
        }
        let samples = unsafe { slice::from_raw_parts(audio.samples, count) };
        if !samples.iter().all(|sample| sample.is_finite()) {
            return Err(unusable("a sample is not a finite number"));
        }
        Ok(MonoAudio {
            samples: samples.to_vec(),
            sample_rate,
        })
    }
}

impl Drop for GeneratedSpeech<'_> {
    fn drop(&mut self) {
        unsafe { (self.api.destroy_audio)(self.native.as_ptr()) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scripted_runtime::{ModelDirectory, Script, calls, scripted};

    const LOADED: &str =
        "create_synthesizer cpu model.onnx voices.bin tokens.txt lexicon-en-us.txt";

    fn load(script: Script, directory: &ModelDirectory) -> Result<Synthesizer, LocalFailure> {
        let files = SynthesizerFiles::in_directory(directory.path());
        Synthesizer::load(&scripted(script), &files)
    }

    #[test]
    fn speech_is_copied_before_the_runtime_frees_it() {
        let directory = ModelDirectory::kokoro();
        let script = Script {
            speech: Some(vec![0.5, -0.25]),
            speech_rate: 24_000,
            ..Script::default()
        };
        let mut synthesizer = load(script, &directory).unwrap();
        let speech = synthesizer.synthesize("Hello, world!", 1).unwrap();
        drop(synthesizer);

        assert_eq!(speech.samples, [0.5, -0.25]);
        assert_eq!(speech.sample_rate, 24_000);
        assert_eq!(
            calls(),
            [
                LOADED,
                "speaker_count",
                "generate speaker=1 Hello, world!",
                "destroy_audio",
                "destroy_synthesizer",
            ]
        );
    }

    #[test]
    fn unusable_speech_fails_and_is_still_freed() {
        let directory = ModelDirectory::kokoro();
        let cases = [
            (None, 24_000, 0),
            (Some(vec![]), 24_000, 1),
            (Some(vec![0.5]), 0, 1),
            (Some(vec![0.5]), -1, 1),
            (Some(vec![0.5, f32::INFINITY]), 24_000, 1),
        ];
        for (speech, speech_rate, freed) in cases {
            let script = Script {
                speech,
                speech_rate,
                ..Script::default()
            };
            let mut synthesizer = load(script, &directory).unwrap();
            let failure = synthesizer.synthesize("hello", 0).unwrap_err();
            assert_eq!(failure.code(), "tts-local-synthesis-failed");
            let destroyed = calls()
                .iter()
                .filter(|call| *call == "destroy_audio")
                .count();
            assert_eq!(destroyed, freed);
        }
    }

    #[test]
    fn text_and_speakers_the_runtime_would_alter_are_refused() {
        let directory = ModelDirectory::kokoro();
        let mut synthesizer = load(Script::default(), &directory).unwrap();
        for (text, speaker, code) in [
            ("hello unheard", 0, "tts-words-not-in-lexicon"),
            ("hello\0world", 0, "tts-text-contains-nul"),
            (" ... ", 0, "tts-empty-text"),
            ("hello", 2, "tts-unknown-speaker"),
            ("hello", u32::MAX, "tts-unknown-speaker"),
        ] {
            let failure = synthesizer.synthesize(text, speaker).unwrap_err();
            assert_eq!(failure.code(), code);
        }
        assert!(!calls().iter().any(|call| call.starts_with("generate")));
    }

    #[test]
    fn unusable_lexicons_fail_before_the_runtime_sees_them() {
        let directory = ModelDirectory::kokoro();
        directory.write("lexicon-en-us.txt", b"# no entries\n");
        let failure = load(Script::default(), &directory).unwrap_err();
        assert_eq!(failure.code(), "local-lexicon-empty");
        assert!(calls().is_empty());

        directory.write("a,b.txt", b"hello h\n");
        let files = SynthesizerFiles {
            lexicon: directory.path().join("a,b.txt"),
            ..SynthesizerFiles::in_directory(directory.path())
        };
        let failure = Synthesizer::load(&scripted(Script::default()), &files).unwrap_err();
        assert_eq!(failure.code(), "local-asset-path-unsupported");
        assert!(calls().is_empty());
    }

    #[test]
    fn a_rejected_model_is_named_and_never_destroyed() {
        let directory = ModelDirectory::kokoro();
        let script = Script {
            accepts_model: false,
            ..Script::default()
        };
        let failure = load(script, &directory).unwrap_err();
        assert!(matches!(
            failure,
            LocalFailure::ModelRejected { path, .. } if path.ends_with("model.onnx")
        ));
        assert_eq!(calls(), [LOADED]);
    }
}
