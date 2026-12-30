#![forbid(unsafe_code)]

use std::fs::File;
use std::io::{self, Read};
use std::path::Path;

use flate2::read::GzDecoder;
use tinyasr::{Files, Models, Transcription, Word, lid};
use viky_core::{EngineFailure, ModuleKind, Transcript, TranscriptState, WordTiming};

const DECODE_CHUNK_SAMPLES: usize = tinyasr::SAMPLE_RATE as usize;
const LANGUAGE_WINDOW_SAMPLES: usize = 30 * DECODE_CHUNK_SAMPLES;
const MAX_INFLATED_BYTES: u64 = 256 * 1024 * 1024;
const _: () = assert!(tinyasr::SAMPLE_RATE as f64 == viky_stt::LOCAL_SAMPLE_RATE);

pub(super) struct Runtime {
    models: Models,
    language_id: lid::Model,
}

impl Runtime {
    pub(super) fn load(path: &Path) -> Result<Self, EngineFailure> {
        let directory = path.parent().ok_or_else(|| {
            failure(
                "model-path-invalid",
                "TinyASR needs a model file within a pack folder",
            )
        })?;
        let vad = inflate(&directory.join("silero_vad.onnx.gz"))?;
        let mut models = Models::load(Files {
            asr: &inflate(path)?,
            vad: &vad,
        })
        .map_err(|detail| load_failed(path, detail))?;
        let lid_path = directory.join("tinylid.bin.gz");
        let mut language_id = lid::Model::from_bytes(&inflate(&lid_path)?)
            .map_err(|detail| load_failed(&lid_path, detail))?;
        language_id
            .set_vad(&vad)
            .map_err(|detail| load_failed(&lid_path, detail))?;
        let threads = std::thread::available_parallelism().map_or(1, |count| count.get().min(4));
        models.set_threads(threads);
        language_id.set_threads(threads);
        Ok(Self {
            models,
            language_id,
        })
    }

    pub(super) fn decode(
        &self,
        pcm: &[f32],
        language: Option<&str>,
        candidates: &[&str],
        context: &str,
        terms: &[&str],
        cancelled: impl Fn() -> bool,
    ) -> Result<Transcript, EngineFailure> {
        check_cancelled(&cancelled)?;
        let language = match language {
            Some(language) => language.to_owned(),
            None if candidates.len() == 1 => candidates[0].to_owned(),
            None => {
                let Some(language) = self.identify(pcm, candidates, &cancelled)? else {
                    return Ok(Transcript::new("", TranscriptState::Final));
                };
                language
            }
        };
        let mut take = Transcription::new(&self.models, &language, tinyasr::DEFAULT_BEAM)
            .map_err(|detail| failure("stt-language-unsupported", detail))?;
        if terms.is_empty() {
            take.set_context(&[(context, 1.0)], tinyasr::DEFAULT_CONTEXT_SCORE);
        } else {
            take.set_context_phrases(terms, tinyasr::DEFAULT_CONTEXT_SCORE);
        }
        let mut transcript = Transcript::new("", TranscriptState::Final);
        transcript.language = Some(take.lang().to_owned());
        let mut timings = Vec::new();
        for chunk in pcm.chunks(DECODE_CHUNK_SAMPLES) {
            take.push(chunk);
            drain(&mut take, &mut transcript.text, &mut timings, &cancelled)?;
        }
        take.finish();
        drain(&mut take, &mut transcript.text, &mut timings, &cancelled)?;
        check_cancelled(&cancelled)?;
        if !timings.is_empty() {
            transcript.words = Some(timings);
        }
        Ok(transcript)
    }

    fn identify(
        &self,
        pcm: &[f32],
        candidates: &[&str],
        cancelled: &impl Fn() -> bool,
    ) -> Result<Option<String>, EngineFailure> {
        for chunk in pcm.chunks(LANGUAGE_WINDOW_SAMPLES) {
            check_cancelled(cancelled)?;
            if let Some((language, _)) = self.language_id.detect(chunk, candidates) {
                return Ok(Some(language));
            }
            if self
                .language_id
                .speech_ranges(chunk)
                .is_some_and(|ranges| !ranges.is_empty())
            {
                return Err(failure(
                    "stt-language-detection-failed",
                    "TinyASR could not identify a language in this pack. Choose a language and retry.",
                ));
            }
        }
        Ok(None)
    }
}

fn drain(
    take: &mut Transcription<'_>,
    text: &mut String,
    timings: &mut Vec<WordTiming>,
    cancelled: &impl Fn() -> bool,
) -> Result<(), EngineFailure> {
    loop {
        check_cancelled(cancelled)?;
        match take.next() {
            Some(words) => append(text, timings, words),
            None => return Ok(()),
        }
    }
}

fn append(text: &mut String, timings: &mut Vec<WordTiming>, words: Vec<Word>) {
    for word in words {
        if !text.is_empty() && !word.join {
            text.push(' ');
        }
        text.push_str(&word.text);
        timings.push(WordTiming {
            word: word.text,
            start: f64::from(word.start),
            end: f64::from(word.end),
        });
    }
}

fn inflate(path: &Path) -> Result<Vec<u8>, EngineFailure> {
    let mut bytes = Vec::new();
    File::open(path)
        .and_then(|file| {
            GzDecoder::new(file)
                .take(MAX_INFLATED_BYTES + 1)
                .read_to_end(&mut bytes)
        })
        .map_err(|error| {
            if error.kind() == io::ErrorKind::NotFound {
                failure(
                    "stt-model-missing",
                    format!("TinyASR needs {}", path.display()),
                )
            } else {
                load_failed(path, error)
            }
        })?;
    if bytes.len() as u64 > MAX_INFLATED_BYTES {
        return Err(load_failed(
            path,
            format!(
                "unpacked size exceeds the {MAX_INFLATED_BYTES}-byte limit after {} bytes; reinstall the pack",
                bytes.len()
            ),
        ));
    }
    Ok(bytes)
}

fn check_cancelled(cancelled: &impl Fn() -> bool) -> Result<(), EngineFailure> {
    if cancelled() {
        return Err(failure(
            "stt-cancelled",
            "TinyASR transcription was cancelled",
        ));
    }
    Ok(())
}

fn failure(code: &str, message: impl Into<String>) -> EngineFailure {
    EngineFailure::recoverable(ModuleKind::Stt, code, message)
}

fn load_failed(path: &Path, detail: impl std::fmt::Display) -> EngineFailure {
    failure(
        "stt-model-load-failed",
        format!("TinyASR could not load {}: {detail}", path.display()),
    )
}
