use tinyasr::{DEFAULT_CONTEXT_SCORE, Event, Session};
use viky_stt::{Failure, HintsSnapshot, LiveTake, Pcm, Transcript};

use crate::catalog::Pack;
use crate::failure::{check_cancelled, detection_failed, usable};
use crate::finished::{Detector, LANGUAGE_WINDOW, SECOND, identify};
use crate::language::{Candidates, Choice, Route};
use crate::words::{Draft, silence};

const PIECE: usize = SECOND / 10;
const ENOUGH_SPEECH: usize = SECOND;

pub(crate) trait Recognizer {
    fn language(&self) -> &str;
    fn push(&mut self, pcm: &[f32]) -> Vec<Event>;
    fn finish(&mut self) -> Vec<Event>;
}

impl Recognizer for Session<'_> {
    fn language(&self) -> &str {
        self.lang()
    }

    fn push(&mut self, pcm: &[f32]) -> Vec<Event> {
        Session::push(self, pcm)
    }

    fn finish(&mut self) -> Vec<Event> {
        Session::finish(self)
    }
}

pub(crate) fn bias(session: &mut Session<'_>, hints: &HintsSnapshot) {
    let terms: Vec<&str> = hints.terms().iter().map(String::as_str).collect();
    if terms.is_empty() {
        session.set_context(&[(hints.context(), 1.0)], DEFAULT_CONTEXT_SCORE);
    } else {
        session.set_context_phrases(&terms, DEFAULT_CONTEXT_SCORE);
    }
}

pub(crate) trait Backend {
    type Detector: Detector;

    fn detector(
        &self,
        packs: &[&'static Pack],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Self::Detector, Failure>;

    fn finished(
        &self,
        choice: Choice,
        detecting: Option<Self::Detector>,
        hints: &HintsSnapshot,
        pcm: &[f32],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure>;

    fn recognize(
        &self,
        choice: Choice,
        detecting: Option<Self::Detector>,
        hints: &HintsSnapshot,
        cancelled: &dyn Fn() -> bool,
        run: &mut dyn FnMut(&mut dyn Recognizer) -> Result<Transcript, Failure>,
    ) -> Result<Transcript, Failure>;
}

pub(crate) fn transcribe(
    backend: &impl Backend,
    packs: &[&'static Pack],
    audio: Pcm<'_>,
    hints: &HintsSnapshot,
    cancelled: &dyn Fn() -> bool,
) -> Result<Transcript, Failure> {
    check_cancelled(cancelled)?;
    let pcm = usable(audio)?;
    let (choice, detecting) = match Route::new(packs, hints.language())? {
        Route::Fixed(choice) => (choice, None),
        Route::Detect(_) if pcm.is_empty() => return Ok(silence()),
        Route::Detect(candidates) => {
            let detector = backend.detector(packs, cancelled)?;
            match identify(&detector, pcm, &candidates.codes(), cancelled)? {
                Some(language) => (candidates.detected(&language)?, Some(detector)),
                None => return Ok(silence()),
            }
        }
    };
    backend.finished(choice, detecting, hints, pcm, cancelled)
}

pub(crate) fn live(
    backend: &impl Backend,
    packs: &[&'static Pack],
    take: &mut dyn LiveTake,
    hints: &HintsSnapshot,
    cancelled: &dyn Fn() -> bool,
) -> Result<Transcript, Failure> {
    check_cancelled(cancelled)?;
    let (choice, opening, detecting) = match Route::new(packs, hints.language())? {
        Route::Fixed(choice) => (choice, Opening::default(), None),
        Route::Detect(candidates) => {
            let detector = backend.detector(packs, cancelled)?;
            match Opening::listen(take, &detector, &candidates, cancelled)? {
                Some((choice, opening)) => (choice, opening, Some(detector)),
                None => return Ok(silence()),
            }
        }
    };
    backend.recognize(choice, detecting, hints, cancelled, &mut |recognizer| {
        follow(take, recognizer, &opening, cancelled)
    })
}

#[derive(Debug, Default)]
struct Opening {
    audio: Vec<f32>,
    origin: usize,
    stopped: bool,
}

impl Opening {
    fn listen(
        take: &mut dyn LiveTake,
        detector: &impl Detector,
        candidates: &Candidates,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Option<(Choice, Self)>, Failure> {
        let mut heard = Self::default();
        let mut next_check = SECOND;
        loop {
            check_cancelled(cancelled)?;
            let Some(pcm) = take.next()? else {
                check_cancelled(cancelled)?;
                heard.stopped = true;
                if detector.speech_in(&heard.audio).is_empty() {
                    return Ok(None);
                }
                return heard.decide(detector, candidates, cancelled).map(Some);
            };
            let mut rest = usable(pcm)?;
            while !rest.is_empty() {
                let (head, tail) = rest.split_at(rest.len().min(next_check - heard.audio.len()));
                heard.audio.extend_from_slice(head);
                rest = tail;
                if heard.audio.len() < next_check {
                    break;
                }
                check_cancelled(cancelled)?;
                let speech = detector.speech_in(&heard.audio);
                if is_enough(&speech, heard.audio.len()) {
                    let (choice, mut heard) = heard.decide(detector, candidates, cancelled)?;
                    heard.audio.extend_from_slice(rest);
                    return Ok(Some((choice, heard)));
                }
                if heard.audio.len() + SECOND > LANGUAGE_WINDOW {
                    heard.forget_silence(&speech);
                }
                next_check = heard.audio.len() + SECOND;
            }
        }
    }

    fn decide(
        self,
        detector: &impl Detector,
        candidates: &Candidates,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<(Choice, Self), Failure> {
        check_cancelled(cancelled)?;
        let language = detector
            .language(&self.audio, &candidates.codes())
            .ok_or_else(detection_failed)?;
        check_cancelled(cancelled)?;
        Ok((candidates.detected(&language)?, self))
    }

    fn forget_silence(&mut self, speech: &[(usize, usize)]) {
        let overlap = self.audio.len() - SECOND;
        let kept_from = speech
            .first()
            .map_or(overlap, |(start, _)| overlap.min(*start));
        self.audio.drain(..kept_from);
        self.origin += kept_from;
    }

    fn origin_seconds(&self) -> f64 {
        self.origin as f64 / SECOND as f64
    }
}

fn is_enough(speech: &[(usize, usize)], heard: usize) -> bool {
    speech.iter().any(|(_, end)| *end < heard)
        || speech.iter().map(|(start, end)| end - start).sum::<usize>() >= ENOUGH_SPEECH
}

fn follow(
    take: &mut dyn LiveTake,
    recognizer: &mut dyn Recognizer,
    opening: &Opening,
    cancelled: &dyn Fn() -> bool,
) -> Result<Transcript, Failure> {
    let mut draft = Draft::new(recognizer.language(), opening.origin_seconds());
    feed(&opening.audio, take, recognizer, &mut draft, cancelled)?;
    if !opening.stopped {
        let mut buffer = Vec::new();
        loop {
            check_cancelled(cancelled)?;
            let Some(pcm) = take.next()? else { break };
            buffer.clear();
            buffer.extend_from_slice(usable(pcm)?);
            feed(&buffer, take, recognizer, &mut draft, cancelled)?;
        }
    }
    check_cancelled(cancelled)?;
    draft.fold(recognizer.finish());
    check_cancelled(cancelled)?;
    Ok(draft.finish())
}

fn feed(
    audio: &[f32],
    take: &mut dyn LiveTake,
    recognizer: &mut dyn Recognizer,
    draft: &mut Draft,
    cancelled: &dyn Fn() -> bool,
) -> Result<(), Failure> {
    for piece in audio.chunks(PIECE) {
        check_cancelled(cancelled)?;
        let events = recognizer.push(piece);
        check_cancelled(cancelled)?;
        if events.is_empty() {
            continue;
        }
        draft.fold(events);
        if let Some(visible) = draft.changed() {
            take.update(visible)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests;
