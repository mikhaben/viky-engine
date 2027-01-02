use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::ops::Range;

use tinyasr::Word;
use viky_stt::{Hints, TranscriptState, code};

use super::*;
use crate::catalog::pack;

const LOUD: f32 = 0.5;
const PAD: usize = SECOND / 5;

#[derive(Default)]
struct Stage {
    answer: Option<&'static str>,
    events: RefCell<VecDeque<Vec<Event>>>,
    last: RefCell<Vec<Event>>,
    detectors: Cell<usize>,
    windows: RefCell<Vec<Range<usize>>>,
    opened: RefCell<Vec<Choice>>,
    pieces: RefCell<Vec<Vec<f32>>>,
    log: RefCell<Vec<&'static str>>,
}

impl Detector for &Stage {
    fn speech_in(&self, pcm: &[f32]) -> Vec<(usize, usize)> {
        self.log.borrow_mut().push("speech");
        let mut ranges: Vec<(usize, usize)> = Vec::new();
        for (index, _) in pcm.iter().enumerate().filter(|(_, sample)| **sample != 0.0) {
            match ranges.last_mut() {
                Some((_, end)) if index <= *end + PAD => *end = index + 1,
                _ => ranges.push((index, index + 1)),
            }
        }
        ranges
            .into_iter()
            .filter(|(start, end)| end - start >= SECOND / 4)
            .map(|(start, end)| (start.saturating_sub(PAD), (end + PAD).min(pcm.len())))
            .collect()
    }

    fn language(&self, pcm: &[f32], candidates: &[&str]) -> Option<String> {
        self.log.borrow_mut().push("language");
        self.windows.borrow_mut().push(0..pcm.len());
        let answer = self.answer.filter(|_| !self.speech_in(pcm).is_empty())?;
        candidates.contains(&answer).then(|| answer.to_owned())
    }
}

struct Scripted<'a> {
    stage: &'a Stage,
    language: &'static str,
}

impl Recognizer for Scripted<'_> {
    fn language(&self) -> &str {
        self.language
    }

    fn push(&mut self, pcm: &[f32]) -> Vec<Event> {
        self.stage.log.borrow_mut().push("push");
        self.stage.pieces.borrow_mut().push(pcm.to_vec());
        self.stage
            .events
            .borrow_mut()
            .pop_front()
            .unwrap_or_default()
    }

    fn finish(&mut self) -> Vec<Event> {
        self.stage.log.borrow_mut().push("finish");
        self.stage.last.take()
    }
}

impl<'a> Backend for &'a Stage {
    type Detector = &'a Stage;

    fn detector(
        &self,
        _packs: &[&'static Pack],
        _cancelled: &dyn Fn() -> bool,
    ) -> Result<Self::Detector, Failure> {
        self.log.borrow_mut().push("detector");
        self.detectors.set(self.detectors.get() + 1);
        Ok(self)
    }

    fn finished(
        &self,
        choice: Choice,
        _detecting: Option<Self::Detector>,
        _hints: &HintsSnapshot,
        pcm: &[f32],
        _cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure> {
        self.opened.borrow_mut().push(choice);
        self.pieces.borrow_mut().push(pcm.to_vec());
        Ok(silence())
    }

    fn recognize(
        &self,
        choice: Choice,
        _detecting: Option<Self::Detector>,
        _hints: &HintsSnapshot,
        _cancelled: &dyn Fn() -> bool,
        run: &mut dyn FnMut(&mut dyn Recognizer) -> Result<Transcript, Failure>,
    ) -> Result<Transcript, Failure> {
        self.opened.borrow_mut().push(choice);
        run(&mut Scripted {
            stage: self,
            language: choice.language,
        })
    }
}

impl Stage {
    fn hearing(answer: &'static str) -> Self {
        Self {
            answer: Some(answer),
            ..Self::default()
        }
    }

    fn recognized(&self) -> Vec<f32> {
        self.pieces.borrow().concat()
    }
}

#[derive(Default)]
struct Take {
    buffers: VecDeque<Vec<f32>>,
    current: Vec<f32>,
    rate_hz: Option<u32>,
    updates: Vec<Transcript>,
}

impl Take {
    fn of(pcm: &[f32], buffer: usize) -> Self {
        Self {
            buffers: pcm.chunks(buffer).map(<[f32]>::to_vec).collect(),
            ..Self::default()
        }
    }

    fn texts(&self) -> Vec<&str> {
        self.updates
            .iter()
            .map(|update| update.text.as_str())
            .collect()
    }
}

impl LiveTake for Take {
    fn next(&mut self) -> Result<Option<Pcm<'_>>, Failure> {
        let Some(buffer) = self.buffers.pop_front() else {
            return Ok(None);
        };
        self.current = buffer;
        Ok(Some(Pcm {
            mono: &self.current,
            rate_hz: self.rate_hz.unwrap_or(16_000),
        }))
    }

    fn update(&mut self, visible: Transcript) -> Result<(), Failure> {
        self.updates.push(visible);
        Ok(())
    }
}

fn hints(language: Option<&str>) -> HintsSnapshot {
    HintsSnapshot::freeze(&Hints {
        language: language.map(str::to_owned),
        ..Hints::default()
    })
}

fn packs(ids: &[&str]) -> Vec<&'static Pack> {
    ids.iter()
        .map(|id| pack(id).expect("a catalogue pack"))
        .collect()
}

fn run(
    stage: &Stage,
    ids: &[&str],
    take: &mut Take,
    language: Option<&str>,
) -> Result<Transcript, Failure> {
    live(&stage, &packs(ids), take, &hints(language), &|| false)
}

fn numbered(seconds: f64) -> Vec<f32> {
    (0..samples(seconds))
        .map(|index| LOUD + index as f32 * 1e-6)
        .collect()
}

fn quiet(seconds: f64) -> Vec<f32> {
    vec![0.0; samples(seconds)]
}

fn samples(seconds: f64) -> usize {
    (seconds * SECOND as f64) as usize
}

fn word(text: &str, start: f32) -> Word {
    Word {
        text: text.to_owned(),
        start,
        end: start + 0.5,
        join: false,
    }
}

fn partial(open: &[&str], tail: &[&str]) -> Event {
    let words = |texts: &[&str]| texts.iter().map(|text| word(text, 0.0)).collect();
    Event::Partial {
        open: words(open),
        tail: words(tail),
    }
}

fn commit(texts: &[&str]) -> Event {
    Event::Commit(texts.iter().map(|text| word(text, 0.0)).collect())
}

#[test]
fn a_fixed_language_or_a_single_candidate_never_loads_the_detector() {
    for (ids, language, expected) in [
        (&["en-ru-uk", "fr-de"][..], Some("de"), ("fr-de", "de")),
        (&["el"][..], None, ("el", "el")),
    ] {
        let stage = Stage::default();
        let speech = numbered(0.3);
        let mut take = Take::of(&speech, 700);
        run(&stage, ids, &mut take, language).unwrap();
        transcribe(
            &&stage,
            &packs(ids),
            Pcm {
                mono: &speech,
                rate_hz: 16_000,
            },
            &hints(language),
            &|| false,
        )
        .unwrap();
        assert_eq!(stage.detectors.get(), 0);
        for choice in stage.opened.borrow().iter() {
            assert_eq!((choice.pack.id, choice.language), expected);
        }
        assert_eq!(stage.opened.borrow().len(), 2);
    }
}

#[test]
fn automatic_choice_covers_every_permitted_pack() {
    let stage = Stage::hearing("de");
    let speech = numbered(3.0);
    run(
        &stage,
        &["en-ru-uk", "fr-de"],
        &mut Take::of(&speech, 1_600),
        None,
    )
    .unwrap();
    assert_eq!(stage.opened.borrow()[0].pack.id, "fr-de");
    assert_eq!(*stage.windows.borrow(), vec![0..SECOND]);
    assert!(
        stage.recognized() == speech,
        "every sample reaches the recognizer once, in order"
    );
}

#[test]
fn a_buffer_longer_than_the_check_interval_keeps_its_remainder() {
    let stage = Stage::hearing("ru");
    let speech = numbered(4.3);
    run(
        &stage,
        &["en-ru-uk"],
        &mut Take::of(&speech, usize::MAX),
        None,
    )
    .unwrap();
    assert_eq!(*stage.windows.borrow(), vec![0..SECOND]);
    assert!(stage.recognized() == speech);
    assert!(
        stage
            .pieces
            .borrow()
            .iter()
            .all(|piece| piece.len() <= PIECE)
    );
}

#[test]
fn a_finished_short_phrase_decides_before_a_second_of_speech() {
    let stage = Stage::hearing("uk");
    let audio = [quiet(0.2), numbered(0.3), quiet(5.0)].concat();
    run(&stage, &["en-ru-uk"], &mut Take::of(&audio, 1_600), None).unwrap();
    assert_eq!(*stage.windows.borrow(), vec![0..SECOND]);
}

#[test]
fn an_unfinished_short_phrase_waits_for_more_speech() {
    let stage = Stage::hearing("uk");
    let audio = [quiet(0.6), numbered(2.0)].concat();
    run(&stage, &["en-ru-uk"], &mut Take::of(&audio, 1_600), None).unwrap();
    assert_eq!(*stage.windows.borrow(), vec![0..2 * SECOND]);
}

#[test]
fn stop_decides_on_whatever_speech_there_is() {
    let stage = Stage::hearing("en");
    let audio = [quiet(0.3), numbered(0.5)].concat();
    run(&stage, &["en-ru-uk"], &mut Take::of(&audio, 1_600), None).unwrap();
    assert_eq!(*stage.windows.borrow(), vec![0..audio.len()]);
    assert!(stage.recognized() == audio);
}

#[test]
fn silence_never_chooses_a_language() {
    for seconds in [0.0, 0.4, 1.0, 95.0] {
        let stage = Stage::hearing("en");
        let mut take = Take::of(&quiet(seconds), 1_600);
        let result = run(&stage, &["en-ru-uk"], &mut take, None).unwrap();
        assert_eq!(result, silence());
        assert!(take.updates.is_empty());
        assert!(stage.windows.borrow().is_empty() && stage.opened.borrow().is_empty());
    }
}

#[test]
fn long_leading_silence_stays_bounded_and_keeps_absolute_word_times() {
    let stage = Stage::hearing("en");
    let lead = 95.5;
    let speech = numbered(2.5);
    let audio = [quiet(lead), speech.clone()].concat();
    let final_word = word("hello", 0.0);
    stage.last.replace(vec![Event::Commit(vec![final_word])]);
    let result = run(&stage, &["en-ru-uk"], &mut Take::of(&audio, 1_600), None).unwrap();

    assert!(
        stage
            .windows
            .borrow()
            .iter()
            .all(|window| window.end <= LANGUAGE_WINDOW)
    );
    let heard = stage.recognized();
    assert!(heard.ends_with(&speech));
    let dropped = audio.len() - heard.len();
    assert!(
        heard.len() - speech.len() >= SECOND / 2,
        "overlap before the speech is kept"
    );
    let words = result.words.unwrap();
    assert_eq!(words[0].start_seconds, dropped as f64 / SECOND as f64);
}

#[test]
fn speech_crossing_the_window_end_is_not_cut() {
    for lead in [28.9, 29.3, 29.6, 29.9] {
        let stage = Stage::hearing("en");
        let speech = numbered(3.0);
        let audio = [quiet(lead), speech.clone()].concat();
        run(&stage, &["en-ru-uk"], &mut Take::of(&audio, 1_600), None).unwrap();
        assert!(stage.recognized().ends_with(&speech), "lead of {lead} s");
    }
}

#[test]
fn a_detector_without_an_answer_fails_by_name() {
    let stage = Stage::default();
    let failure = run(
        &stage,
        &["en-ru-uk"],
        &mut Take::of(&numbered(2.0), 1_600),
        None,
    )
    .unwrap_err();
    assert_eq!(failure.code, "stt-language-detection-failed");
}

#[test]
fn updates_carry_the_whole_visible_text_and_only_the_result_is_final() {
    let stage = Stage::default();
    stage.events.replace(VecDeque::from([
        vec![partial(&[], &["helo"])],
        vec![Event::Eou { at: 0.2, p: 0.1 }],
        vec![partial(&["Hello"], &["wor"])],
        vec![partial(&["Hello"], &["wor"])],
        vec![commit(&["Hello", "world."]), partial(&[], &["next"])],
        vec![partial(&[], &[])],
        vec![commit(&["Again."]), partial(&["More"], &[])],
    ]));
    stage
        .last
        .replace(vec![commit(&["More."]), partial(&[], &[])]);
    let mut take = Take::of(&numbered(0.8), PIECE);
    let result = run(&stage, &["en-ru-uk"], &mut take, Some("en")).unwrap();
    assert_eq!(
        take.texts(),
        [
            "helo",
            "Hello wor",
            "Hello world. next",
            "Hello world.",
            "Hello world. Again. More"
        ]
    );
    assert!(
        take.updates
            .iter()
            .all(|update| update.state == TranscriptState::Preview)
    );
    assert_eq!(result.text, "Hello world. Again. More.");
    assert_eq!(result.state, TranscriptState::Final);
    assert_eq!(result.language.as_deref(), Some("en"));
    assert_eq!(result.words.unwrap().len(), 4);
}

#[test]
fn replacing_committed_words_rewrites_the_text_and_joined_words_stay_together() {
    let stage = Stage::default();
    let joined = Word {
        join: true,
        ..word("界", 0.5)
    };
    stage
        .events
        .replace(VecDeque::from([vec![commit(&["draft"])]]));
    stage
        .last
        .replace(vec![Event::Replace(vec![word("世", 0.0), joined])]);
    let result = run(
        &stage,
        &["en-ru-uk"],
        &mut Take::of(&numbered(0.1), PIECE),
        Some("en"),
    );
    assert_eq!(result.unwrap().text, "世界");
}

#[test]
fn a_provisional_tail_never_reaches_the_final_result() {
    let stage = Stage::default();
    stage
        .events
        .replace(VecDeque::from([vec![partial(&["maybe"], &["not"])]]));
    let mut take = Take::of(&numbered(0.1), PIECE);
    let result = run(&stage, &["en-ru-uk"], &mut take, Some("en")).unwrap();
    assert_eq!(take.texts(), ["maybe not"]);
    assert_eq!((result.text.as_str(), result.words), ("", None));
}

#[test]
fn cancelling_at_any_point_ends_the_take_without_a_later_step() {
    let script = || {
        let stage = Stage::hearing("en");
        stage.events.replace(
            (0..30)
                .map(|index| vec![partial(&[], &[["a", "b"][index % 2]])])
                .collect(),
        );
        stage.last.replace(vec![commit(&["late"])]);
        stage
    };
    let audio = numbered(1.5);
    let polls = Cell::new(0);
    let counting = || {
        polls.set(polls.get() + 1);
        false
    };
    let complete = script();
    live(
        &&complete,
        &packs(&["en-ru-uk"]),
        &mut Take::of(&audio, 1_600),
        &hints(None),
        &counting,
    )
    .unwrap();
    let total = polls.get();
    assert!(total > 30);

    let mut steps_seen = Vec::new();
    for stop_at in 1..=total {
        let stage = script();
        let polls = Cell::new(0);
        let steps_when_cancelled = Cell::new(None);
        let mut take = Take::of(&audio, 1_600);
        let failure = live(
            &&stage,
            &packs(&["en-ru-uk"]),
            &mut take,
            &hints(None),
            &|| {
                polls.set(polls.get() + 1);
                if polls.get() >= stop_at {
                    steps_when_cancelled.set(
                        steps_when_cancelled
                            .get()
                            .or(Some(stage.log.borrow().len())),
                    );
                }
                polls.get() >= stop_at
            },
        )
        .unwrap_err();
        assert_eq!(failure.code, code::CANCELLED);
        assert_eq!(steps_when_cancelled.get(), Some(stage.log.borrow().len()));
        steps_seen.extend(stage.log.borrow().last().copied());
    }
    for step in ["detector", "speech", "push", "finish"] {
        assert!(
            steps_seen.contains(&step),
            "no cancellation landed after {step}"
        );
    }
}

#[test]
fn unusable_audio_fails_by_name_before_any_decode() {
    for language in [None, Some("en")] {
        let stage = Stage::hearing("en");
        let mut take = Take::of(&numbered(0.1), 1_600);
        take.rate_hz = Some(48_000);
        let failure = run(&stage, &["en-ru-uk"], &mut take, language).unwrap_err();
        assert_eq!(failure.code, code::SAMPLE_RATE_MISMATCH);
        assert!(failure.message.contains("48000"));

        let mut take = Take::of(&[0.0, f32::NAN], 1_600);
        let failure = run(&stage, &["en-ru-uk"], &mut take, language).unwrap_err();
        assert_eq!(failure.code, "stt-audio-not-finite");
        assert!(stage.pieces.borrow().is_empty());
    }
    let stage = Stage::hearing("en");
    let failure = transcribe(
        &&stage,
        &packs(&["en-ru-uk"]),
        Pcm {
            mono: &[f32::INFINITY],
            rate_hz: 16_000,
        },
        &hints(None),
        &|| false,
    )
    .unwrap_err();
    assert_eq!(failure.code, "stt-audio-not-finite");
    assert!(stage.log.borrow().is_empty());
}

#[test]
fn an_unknown_language_fails_before_the_take_is_read() {
    let stage = Stage::default();
    let mut take = Take::of(&numbered(0.1), 1_600);
    let failure = run(&stage, &["en-ru-uk"], &mut take, Some("de")).unwrap_err();
    assert_eq!(failure.code, "stt-language-unsupported");
    assert_eq!(take.buffers.len(), 1);
}
