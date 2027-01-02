use std::sync::Arc;

use tinyasr::{DEFAULT_BEAM, DEFAULT_CONTEXT_SCORE, Models, Transcription, lid};
use viky_stt::{Failure, TimedWord, Transcript, TranscriptState};

use crate::failure::{LANGUAGE_UNSUPPORTED, check_cancelled, detection_failed};
use crate::words::{append, transcript};

pub(crate) const SECOND: usize = tinyasr::SAMPLE_RATE as usize;
pub(crate) const LANGUAGE_WINDOW: usize = 30 * SECOND;

pub(crate) trait Detector {
    fn speech_in(&self, pcm: &[f32]) -> Vec<(usize, usize)>;
    fn language(&self, pcm: &[f32], candidates: &[&str]) -> Option<String>;
}

impl Detector for lid::Model {
    fn speech_in(&self, pcm: &[f32]) -> Vec<(usize, usize)> {
        self.speech_ranges(pcm).unwrap_or_default()
    }

    fn language(&self, pcm: &[f32], candidates: &[&str]) -> Option<String> {
        self.detect(pcm, candidates).map(|(language, _)| language)
    }
}

impl<Inner: Detector> Detector for Arc<Inner> {
    fn speech_in(&self, pcm: &[f32]) -> Vec<(usize, usize)> {
        Inner::speech_in(self, pcm)
    }

    fn language(&self, pcm: &[f32], candidates: &[&str]) -> Option<String> {
        Inner::language(self, pcm, candidates)
    }
}

pub(crate) fn identify(
    detector: &impl Detector,
    pcm: &[f32],
    candidates: &[&str],
    cancelled: &dyn Fn() -> bool,
) -> Result<Option<String>, Failure> {
    for window in pcm.chunks(LANGUAGE_WINDOW) {
        check_cancelled(cancelled)?;
        if let Some(language) = detector.language(window, candidates) {
            return Ok(Some(language));
        }
        if !detector.speech_in(window).is_empty() {
            return Err(detection_failed());
        }
    }
    Ok(None)
}

pub(crate) fn decode(
    models: &Models,
    language: &str,
    context: &str,
    terms: &[&str],
    pcm: &[f32],
    cancelled: &dyn Fn() -> bool,
) -> Result<Transcript, Failure> {
    let mut take = Transcription::new(models, language, DEFAULT_BEAM)
        .map_err(|detail| Failure::new(LANGUAGE_UNSUPPORTED, detail))?;
    if terms.is_empty() {
        take.set_context(&[(context, 1.0)], DEFAULT_CONTEXT_SCORE);
    } else {
        take.set_context_phrases(terms, DEFAULT_CONTEXT_SCORE);
    }
    let language = take.lang().to_owned();
    let mut text = String::new();
    let mut timings = Vec::new();
    for chunk in pcm.chunks(SECOND) {
        take.push(chunk);
        drain(&mut take, &mut text, &mut timings, cancelled)?;
    }
    take.finish();
    drain(&mut take, &mut text, &mut timings, cancelled)?;
    check_cancelled(cancelled)?;
    Ok(transcript(
        TranscriptState::Final,
        Some(&language),
        text,
        timings,
    ))
}

fn drain(
    take: &mut Transcription<'_>,
    text: &mut String,
    timings: &mut Vec<TimedWord>,
    cancelled: &dyn Fn() -> bool,
) -> Result<(), Failure> {
    loop {
        check_cancelled(cancelled)?;
        match take.next() {
            Some(words) => append(text, timings, words, 0.0),
            None => return Ok(()),
        }
    }
}
