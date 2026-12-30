#![forbid(unsafe_code)]

use std::collections::VecDeque;
use std::ops::Range;

use viky_stt::{
    BlankRecovery, Completion, DecodeOutcome, DetectorId, Hints, HintsSnapshot, JoinStyle,
    LanguageSupport, NativeDecode, NativeWord, SegmentOutcome, SpeechEvidence, StreamingEffect,
    StreamingTake, StreamingTakeOptions, Transcript, TranscriptState, VocabularyCorrector,
    WordAgreement, code,
};

const SECOND: usize = 16_000;
const SIX_ENDERS: [&str; 6] = ["one.", "two.", "three.", "four.", "five.", "six."];
const UNPUNCTUATED: [&str; 7] = [
    "alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf",
];

struct Run {
    decodes: Vec<Range<usize>>,
    trailing_silence: Vec<usize>,
    languages: Vec<Option<String>>,
    updates: Vec<Transcript>,
    completion: Option<Completion>,
}

impl Run {
    fn states(&self) -> Vec<TranscriptState> {
        self.updates.iter().map(|update| update.state).collect()
    }

    fn locks(&self) -> Vec<&str> {
        self.updates
            .iter()
            .filter(|update| update.state == TranscriptState::Locked)
            .map(|update| update.text.as_str())
            .collect()
    }

    fn final_transcript(&self) -> &Transcript {
        match &self.completion {
            Some(Completion::Transcribed(transcript)) => transcript,
            other => panic!("the take did not transcribe: {other:?}"),
        }
    }

    fn assert_every_lock_prefixes_what_follows(&self) {
        let last = self.final_transcript();
        for (index, lock) in self.updates.iter().enumerate() {
            if lock.state != TranscriptState::Locked {
                continue;
            }
            for later in self.updates[index + 1..].iter().chain([last]) {
                assert!(
                    later.text.starts_with(&lock.text),
                    "{:?} does not extend the lock {:?}",
                    later.text,
                    lock.text
                );
            }
        }
    }
}

fn options() -> StreamingTakeOptions {
    StreamingTakeOptions {
        languages: LanguageSupport::only(["en", "fr"]),
        join: JoinStyle::SingleSpace,
        blank_recovery: BlankRecovery::Unpromoted,
    }
}

fn hints(terms: &[&str]) -> Hints {
    Hints {
        language: Some("en".to_owned()),
        context: String::new(),
        terms: terms.iter().map(|term| (*term).to_owned()).collect(),
    }
}

#[test]
fn nano_tail_requires_two_complete_mel_frames() {
    let snapshot = HintsSnapshot::freeze(&hints(&[]));
    for (count, decodes) in [(319, false), (320, true)] {
        let mut take = StreamingTake::start_cohere_nano(&snapshot, SECOND as f64, options())
            .expect("Nano admits 16 kHz audio");
        assert!(take.on_audio(count).is_empty());
        let effects = take.end_audio();
        if decodes {
            assert!(matches!(
                effects.as_slice(),
                [StreamingEffect::Decode { samples, trailing_silence_samples: 0, .. }] if samples == &(0..count)
            ));
        } else {
            assert!(
                matches!(
                    effects.as_slice(),
                    [StreamingEffect::Finish(Completion::Transcribed(_))]
                ),
                "a {count}-sample tail must settle without inference: {effects:?}"
            );
        }
    }
}

fn run(
    terms: &[&str],
    chunks: &[usize],
    model: impl FnMut(usize, &Range<usize>) -> NativeDecode,
) -> Run {
    run_with(
        terms,
        chunks,
        options(),
        &SpeechEvidence::Unavailable,
        model,
    )
}

fn run_with(
    terms: &[&str],
    chunks: &[usize],
    options: StreamingTakeOptions,
    evidence: &SpeechEvidence,
    mut model: impl FnMut(usize, &Range<usize>) -> NativeDecode,
) -> Run {
    let snapshot = HintsSnapshot::freeze(&hints(terms));
    let mut take =
        StreamingTake::start(&snapshot, SECOND as f64, options).expect("the take is admissible");
    let mut run = Run {
        decodes: Vec::new(),
        trailing_silence: Vec::new(),
        languages: Vec::new(),
        updates: Vec::new(),
        completion: None,
    };
    for chunk in chunks.iter().copied().map(Some).chain([None]) {
        let mut pending: VecDeque<StreamingEffect> = match chunk {
            Some(count) => take.on_audio(count),
            None => take.end_audio(),
        }
        .into();
        while let Some(effect) = pending.pop_front() {
            match effect {
                StreamingEffect::Decode {
                    token,
                    samples,
                    trailing_silence_samples,
                    language,
                } => {
                    let decode = model(run.decodes.len(), &samples);
                    run.decodes.push(samples);
                    run.trailing_silence.push(trailing_silence_samples);
                    run.languages.push(language);
                    let outcome = DecodeOutcome::Decoded(decode);
                    pending.extend(take.on_decoded(token, outcome, evidence));
                }
                StreamingEffect::Update(transcript) => run.updates.push(transcript),
                StreamingEffect::Finish(completion) => run.completion = Some(completion),
                StreamingEffect::DiscardAudio { .. } | StreamingEffect::AbortDecode { .. } => {}
            }
        }
    }
    run
}

fn timed(words: impl IntoIterator<Item = (String, f64)>) -> NativeDecode {
    let words: Vec<NativeWord> = words
        .into_iter()
        .map(|(text, start_seconds)| NativeWord {
            text,
            start_seconds,
            end_seconds: Some(start_seconds + 0.25),
            confidence: Some(0.9),
        })
        .collect();
    NativeDecode {
        text: words
            .iter()
            .map(|word| word.text.as_str())
            .collect::<Vec<_>>()
            .join(" "),
        confidence: Some(0.9),
        words: Some(words),
        ..NativeDecode::default()
    }
}

fn half_second_words(words: &[&str]) -> NativeDecode {
    timed(
        words
            .iter()
            .enumerate()
            .map(|(index, word)| ((*word).to_owned(), index as f64 * 0.5)),
    )
}

fn with_confidence(words: &[&str], confidence: impl Fn(usize) -> Option<f32>) -> Vec<NativeWord> {
    let mut words = half_second_words(words).words.unwrap_or_default();
    for (index, word) in words.iter_mut().enumerate() {
        word.confidence = confidence(index);
    }
    words
}

fn timings(transcript: &Transcript) -> Option<Vec<(&str, f64, f64)>> {
    Some(
        transcript
            .words
            .as_ref()?
            .iter()
            .map(|word| (word.text.as_str(), word.start_seconds, word.end_seconds))
            .collect(),
    )
}

fn one_word_per_second(words: &[String], window: &Range<usize>) -> NativeDecode {
    let first = window.start / SECOND;
    let heard = (window.end / SECOND + 1).min(words.len());
    timed((first..heard).map(|second| (words[second].clone(), (second - first) as f64)))
}

fn numbered(range: Range<usize>) -> Vec<String> {
    range.map(|index| format!("w{index}")).collect()
}

fn fold_three(words: &[NativeWord]) -> Option<Vec<String>> {
    let mut agreement = WordAgreement::new();
    assert_eq!(agreement.fold(words), None);
    assert_eq!(agreement.fold(words), None);
    let commit = agreement.fold(words)?;
    Some(commit.words.into_iter().map(|word| word.text).collect())
}

#[test]
fn only_a_confident_commit_boundary_locks_when_the_aggregate_is_identical() {
    let low_at = |low: usize| {
        with_confidence(&SIX_ENDERS, |index| {
            Some(if index == low { 0.2 } else { 0.9 })
        })
    };
    assert_eq!(fold_three(&low_at(3)), None);
    assert_eq!(
        fold_three(&low_at(5)),
        Some(
            SIX_ENDERS[..4]
                .iter()
                .map(|word| (*word).to_owned())
                .collect()
        )
    );
}

#[test]
fn a_forced_commit_checks_its_own_boundary() {
    let force = |low: Option<usize>| {
        let words = with_confidence(&UNPUNCTUATED, |index| {
            Some(if Some(index) == low { 0.5 } else { 0.9 })
        });
        let mut agreement = WordAgreement::new();
        for _ in 0..3 {
            assert_eq!(agreement.fold(&words), None);
        }
        agreement.force_commit()
    };
    assert_eq!(force(Some(5)), None);
    for low in [None, Some(6)] {
        let commit = force(low).expect("the boundary words are confident");
        assert_eq!(
            commit.words,
            half_second_words(&UNPUNCTUATED[..6])
                .words
                .unwrap_or_default()
        );
        assert_eq!(commit.through_seconds, 3.0);
    }
}

#[test]
fn a_word_without_a_score_never_locks() {
    assert_eq!(fold_three(&with_confidence(&SIX_ENDERS, |_| None)), None);
    assert_eq!(
        fold_three(&with_confidence(&SIX_ENDERS, |index| {
            (index != 2).then_some(0.9)
        })),
        None
    );
}

#[test]
fn a_hallucinated_pass_is_ignored_and_a_divergent_one_restarts_the_count() {
    let spoken = with_confidence(&SIX_ENDERS, |_| Some(0.9));
    let hallucinated = with_confidence(&SIX_ENDERS, |_| Some(0.01));
    let other = with_confidence(&["a.", "b.", "c.", "d.", "e.", "f."], |_| Some(0.9));

    let mut agreement = WordAgreement::new();
    for pass in [&spoken, &spoken, &hallucinated] {
        assert_eq!(agreement.fold(pass), None);
    }
    assert!(agreement.fold(&spoken).is_some());

    let mut agreement = WordAgreement::new();
    for pass in [&spoken, &spoken, &other, &spoken, &spoken] {
        assert_eq!(agreement.fold(pass), None);
    }
    assert!(agreement.fold(&spoken).is_some());
}

#[test]
fn a_recased_term_is_locked_in_the_casing_the_final_keeps() {
    let run = run(&["ONE"], &[SECOND; 3], |call, _| match call {
        0..3 => {
            let tail = format!("tail{call}.");
            let mut words = SIX_ENDERS.to_vec();
            words.push(&tail);
            half_second_words(&words)
        }
        _ => half_second_words(&["five.", "six."]),
    });
    assert_eq!(
        run.states(),
        [
            TranscriptState::Preview,
            TranscriptState::Preview,
            TranscriptState::Locked
        ]
    );
    assert_eq!(run.locks(), ["ONE. two. three. four."]);
    assert_eq!(
        run.final_transcript().text,
        "ONE. two. three. four. five. six."
    );
    assert_eq!(
        timings(run.final_transcript()),
        Some(vec![
            ("ONE.", 0.0, 0.25),
            ("two.", 0.5, 0.75),
            ("three.", 1.0, 1.25),
            ("four.", 1.5, 1.75),
            ("five.", 2.0, 2.25),
            ("six.", 2.5, 2.75),
        ])
    );
    assert_eq!(
        run.decodes,
        [
            0..SECOND,
            0..2 * SECOND,
            0..3 * SECOND,
            2 * SECOND..3 * SECOND
        ]
    );
    assert_eq!(run.trailing_silence, [SECOND; 4]);
    assert_eq!(run.languages, vec![Some("en".to_owned()); 4]);
}

#[test]
fn every_lock_prefixes_later_updates_and_the_final() {
    let run = run(&["ONE"], &[SECOND; 6], |call, _| {
        half_second_words(if call < 3 {
            &["one.", "two.", "three.", "four.", "five.", "six.", "tail"]
        } else {
            &["five.", "six.", "seven.", "eight.", "nine.", "ten.", "tail"]
        })
    });
    assert_eq!(
        run.locks(),
        [
            "ONE. two. three. four.",
            "ONE. two. three. four. five. six. seven. eight."
        ]
    );
    run.assert_every_lock_prefixes_what_follows();
}

#[test]
fn a_term_cut_by_the_commit_stays_tentative_until_it_is_whole() {
    let mut words = numbered(0..30);
    words[17] = "code".to_owned();
    words[18] = "x".to_owned();
    let run = run(&["Codex"], &[SECOND; 22], |_, window| {
        one_word_per_second(&words, window)
    });
    assert_eq!(run.locks(), [numbered(0..17).join(" ")]);
    run.assert_every_lock_prefixes_what_follows();
    let expected = [numbered(0..17), vec!["Codex".to_owned()], numbered(19..23)].concat();
    assert_eq!(run.final_transcript().text, expected.join(" "));

    let heard = timings(run.final_transcript()).expect("every word was timed");
    let texts: Vec<&str> = heard.iter().map(|(text, _, _)| *text).collect();
    assert_eq!(texts, expected);
    assert_eq!(
        heard[16..19],
        [
            ("w16", 16.0, 16.25),
            ("Codex", 17.0, 18.25),
            ("w19", 19.0, 19.25)
        ]
    );
}

#[test]
fn one_missing_or_mismatched_timing_leaves_the_final_without_words() {
    let hear = |committed: &NativeDecode, tail: &NativeDecode| {
        run(&[], &[SECOND; 3], |call, _| {
            if call < 3 {
                committed.clone()
            } else {
                tail.clone()
            }
        })
    };
    let committed = half_second_words(&SIX_ENDERS);
    let tail = half_second_words(&["five.", "six."]);
    let without_end = |mut decode: NativeDecode, index: usize| {
        let words = decode.words.as_mut().expect("the decode is timed");
        words[index].end_seconds = None;
        decode
    };
    let untimed = NativeDecode {
        words: None,
        ..tail.clone()
    };
    let other_words = NativeDecode {
        text: "five. seven.".to_owned(),
        ..tail.clone()
    };
    let complete = hear(&committed, &tail);
    assert!(timings(complete.final_transcript()).is_some());
    let open_commit = without_end(committed.clone(), 1);
    let open_tail = without_end(tail.clone(), 1);
    for (label, committed, tail) in [
        ("a committed word has no end", &open_commit, &tail),
        ("a tail word has no end", &committed, &open_tail),
        ("the tail has no words", &committed, &untimed),
        ("the tail words are not its text", &committed, &other_words),
    ] {
        let run = hear(committed, tail);
        assert_eq!(run.locks(), ["one. two. three. four."], "{label}");
        assert!(
            run.final_transcript()
                .text
                .starts_with("one. two. three. four. five.")
        );
        assert_eq!(timings(run.final_transcript()), None, "{label}");
    }
}

#[test]
fn an_unpunctuated_take_locks_at_the_hard_maximum_without_repeating_a_word() {
    let words = numbered(0..30);
    let run = run(&[], &[SECOND; 22], |_, window| {
        one_word_per_second(&words, window)
    });
    let first_lock = run
        .states()
        .iter()
        .position(|state| *state == TranscriptState::Locked);
    assert_eq!(first_lock, Some(19));
    assert_eq!(run.locks(), [numbered(0..18).join(" ")]);
    assert_eq!(run.final_transcript().text, numbered(0..23).join(" "));
}

#[test]
fn words_the_speaker_really_repeated_all_survive() {
    let run = run(&[], &[SECOND; 3], |call, _| {
        half_second_words(if call < 3 { &["go."; 6] } else { &["go."; 2] })
    });
    assert_eq!(run.locks(), ["go. go. go. go."]);
    assert_eq!(run.final_transcript().text, "go. go. go. go. go. go.");
}

#[test]
fn previews_stop_at_the_budget_and_the_final_still_decodes_everything() {
    let run = run(&[], &[SECOND; 61], |_, _| NativeDecode {
        text: "uncommitted".to_owned(),
        ..NativeDecode::default()
    });
    assert_eq!(run.updates.len(), 60);
    assert_eq!(run.decodes.len(), 61);
    assert_eq!(run.decodes.last(), Some(&(0..61 * SECOND)));
    assert_eq!(run.final_transcript().text, "uncommitted");
}

#[test]
fn a_word_timed_past_the_buffer_cannot_move_the_frontier_beyond_it() {
    let run = run(&[], &[SECOND; 3], |_, _| {
        timed(
            ["one.", "two.", "three.", "four.", "five.", "tail"]
                .iter()
                .enumerate()
                .map(|(index, word)| {
                    let start = if index < 3 { index as f64 * 0.5 } else { 100.0 };
                    ((*word).to_owned(), start)
                }),
        )
    });
    assert_eq!(run.decodes.len(), 3);
    assert_eq!(run.final_transcript().text, "one. two. three.");
}

#[test]
fn a_held_commit_with_a_short_tail_keeps_its_words_and_confidence() {
    let term = "north south east west up down left right";
    let starts = [0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 19.75];
    let chunks = [18 * SECOND, SECOND, SECOND];
    let run = run(&[term], &chunks, |_, _| {
        timed(
            UNPUNCTUATED
                .iter()
                .zip(starts)
                .map(|(word, start)| ((*word).to_owned(), start)),
        )
    });
    assert!(run.locks().is_empty());
    assert_eq!(run.decodes.len(), 3);
    let settled = run.final_transcript();
    assert_eq!(settled.text, "alpha bravo charlie delta echo foxtrot");
    assert_eq!(settled.confidence, Some(0.9));
    let expected: Vec<(&str, f64, f64)> = UNPUNCTUATED[..6]
        .iter()
        .zip(starts)
        .map(|(word, start)| (*word, start, start + 0.25))
        .collect();
    assert_eq!(timings(settled), Some(expected));
}

#[test]
fn a_blank_tail_with_qualified_speech_is_reported_as_a_failed_span() {
    let detector = DetectorId("fixture".to_owned());
    let recovering = StreamingTakeOptions {
        blank_recovery: BlankRecovery::Qualified {
            detector: detector.clone(),
        },
        ..options()
    };
    let speech = SpeechEvidence::Speech { detector };
    let model = |call: usize, _: &Range<usize>| {
        if call < 3 {
            half_second_words(&SIX_ENDERS)
        } else {
            NativeDecode::default()
        }
    };

    let recovered = run_with(&[], &[SECOND; 3], recovering, &speech, model);
    let settled = recovered.final_transcript();
    assert_eq!(
        settled.text,
        "one. two. three. four. [untranscribed 0:02–0:03]"
    );
    let segments = settled.segments.as_deref().unwrap_or_default();
    assert!(matches!(
        segments.last().map(|segment| &segment.outcome),
        Some(SegmentOutcome::Failed(failure)) if failure.code == code::SUSPICIOUS_BLANK
    ));
    assert_eq!(
        timings(settled),
        Some(vec![
            ("one.", 0.0, 0.25),
            ("two.", 0.5, 0.75),
            ("three.", 1.0, 1.25),
            ("four.", 1.5, 1.75),
        ])
    );

    let unpromoted = run_with(&[], &[SECOND; 3], options(), &speech, model);
    assert_eq!(unpromoted.final_transcript().text, "one. two. three. four.");
}

#[test]
fn a_stale_or_cancelled_decode_cannot_change_the_take() {
    let snapshot = HintsSnapshot::freeze(&hints(&[]));
    let mut take =
        StreamingTake::start(&snapshot, SECOND as f64, options()).expect("the take is admissible");
    let effects = take.on_audio(SECOND);
    let Some(StreamingEffect::Decode { token, .. }) = effects.first() else {
        panic!("a second of audio did not start a decode");
    };
    assert_eq!(
        take.cancel(),
        [
            StreamingEffect::AbortDecode { token: *token },
            StreamingEffect::Finish(Completion::Cancelled)
        ]
    );
    let late = DecodeOutcome::Decoded(half_second_words(&["late"]));
    assert!(
        take.on_decoded(*token, late, &SpeechEvidence::Unavailable)
            .is_empty()
    );
    assert!(take.cancel().is_empty());
}

#[test]
fn a_decoder_that_cancels_itself_fails_the_take() {
    let snapshot = HintsSnapshot::freeze(&hints(&[]));
    let mut take =
        StreamingTake::start(&snapshot, SECOND as f64, options()).expect("the take is admissible");
    let effects = take.on_audio(SECOND);
    let Some(StreamingEffect::Decode { token, .. }) = effects.first() else {
        panic!("a second of audio did not start a decode");
    };
    let effects = take.on_decoded(
        *token,
        DecodeOutcome::Cancelled,
        &SpeechEvidence::Unavailable,
    );
    assert!(matches!(
        effects.as_slice(),
        [StreamingEffect::Finish(Completion::Failed(failure))] if failure.code == code::CANCELLED
    ));
}

#[test]
fn the_vocabulary_cap_is_named_on_either_side_of_the_limit() {
    let terms = |count: usize| -> Vec<String> {
        (0..count)
            .map(|index| format!("term{index}"))
            .chain([" TERM0 ".to_owned()])
            .collect()
    };
    assert!(VocabularyCorrector::new(&terms(200)).is_ok());
    let failure = VocabularyCorrector::new(&terms(201)).expect_err("201 terms exceed the cap");
    assert_eq!(failure.code, code::VOCABULARY_TOO_LARGE);
    assert!(failure.message.contains("max_terms=200"));
    assert!(failure.message.contains("asked=201"));
}

#[test]
fn an_empty_glossary_leaves_every_byte_alone() {
    let corrector = VocabularyCorrector::new(&[]).expect("no terms are within the cap");
    for text in ["", "  one,\t two…  caf\u{e9} 你好。 "] {
        assert_eq!(corrector.correct(text), text);
    }
}

#[test]
fn correction_absorbs_mishearings_without_capturing_real_words() {
    let correct = |terms: &[&str], text: &str| {
        let terms: Vec<String> = terms.iter().map(|term| (*term).to_owned()).collect();
        VocabularyCorrector::new(&terms)
            .expect("the glossary is within the cap")
            .correct(text)
    };
    assert_eq!(correct(&["Kokoro"], "try cocorro, now"), "try Kokoro, now");
    assert_eq!(correct(&["Codex"], "open code x now"), "open Codex now");
    assert_eq!(
        correct(&["Codex"], "write the code now"),
        "write the code now"
    );
    assert_eq!(correct(&["Codex"], "the code, x is"), "the code, x is");
    assert_eq!(
        correct(&["Kokoro", "Cocoro"], "cocoro and kokoro"),
        "Cocoro and Kokoro"
    );
}

#[test]
fn only_the_opt_in_join_drops_the_space_between_unspaced_scripts() {
    let pieces = ["你好", "世界", "hello", "、", "世界"];
    assert_eq!(JoinStyle::default(), JoinStyle::SingleSpace);
    assert_eq!(
        JoinStyle::SingleSpace.join(pieces),
        "你好 世界 hello 、 世界"
    );
    assert_eq!(JoinStyle::ScriptAware.join(pieces), "你好世界 hello、世界");
}
