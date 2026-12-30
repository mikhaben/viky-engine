use std::collections::VecDeque;
use std::ops::Range;

use crate::agreement::{Commit, WordAgreement};
use crate::blank::{BlankRecovery, BlankVerdict, SpeechEvidence, classify_blank, suspicious_blank};
use crate::failure::Failure;
use crate::hints::{HintsSnapshot, LanguageSupport};
use crate::join::JoinStyle;
use crate::local::{DecodeOutcome, PARAKEET_MINIMUM_SAMPLES, TRAILING_SILENCE_SAMPLES};
use crate::segments::final_transcript;
use crate::timing::{locate_words, timed_words};
use crate::transcript::{
    Completion, LOCAL_SAMPLE_RATE, NativeDecode, NativeWord, Segment, SegmentOutcome, TimedWord,
    Transcript, TranscriptState,
};
use crate::vocabulary::VocabularyCorrector;

pub const PREVIEW_BUDGET_SECONDS: f64 = 60.0;
pub const HARD_MAX_COMMIT_SECONDS: f64 = 20.0;

const CADENCE_SAMPLES: usize = 16_000;
const COHERE_NANO_MINIMUM_SAMPLES: usize = 2 * 160;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DecodeToken(pub u64);

#[derive(Debug, Clone, PartialEq)]
pub enum StreamingEffect {
    Decode {
        token: DecodeToken,
        samples: Range<usize>,
        trailing_silence_samples: usize,
        language: Option<String>,
    },
    AbortDecode {
        token: DecodeToken,
    },
    DiscardAudio {
        before: usize,
    },
    Update(Transcript),
    Finish(Completion),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StreamingTakeOptions {
    pub languages: LanguageSupport,
    pub join: JoinStyle,
    pub blank_recovery: BlankRecovery,
}

#[derive(Debug)]
pub struct StreamingTake {
    language: Option<String>,
    corrector: VocabularyCorrector,
    join: JoinStyle,
    blank_recovery: BlankRecovery,
    minimum_samples: usize,
    trailing_silence_samples: usize,
    agreement: WordAgreement,
    locked: String,
    held: String,
    committed: Option<CommittedWords>,
    window: Range<usize>,
    decoded_through: usize,
    queued: VecDeque<usize>,
    preview_confidence: Option<f32>,
    decoding: Option<Decoding>,
    tokens_issued: u64,
    input: Input,
}

#[derive(Debug, Default)]
struct CommittedWords {
    locked: Vec<TimedWord>,
    held: Vec<TimedWord>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Input {
    Open,
    Ended,
    Finished,
}

#[derive(Debug, Clone, Copy)]
struct Decoding {
    token: DecodeToken,
    pass: Pass,
}

#[derive(Debug, Clone, Copy)]
enum Pass {
    Preview,
    Tail,
}

impl StreamingTake {
    pub fn start(
        hints: &HintsSnapshot,
        sample_rate: f64,
        options: StreamingTakeOptions,
    ) -> Result<Self, Failure> {
        Self::start_with_decoder(
            hints,
            sample_rate,
            options,
            "Parakeet",
            PARAKEET_MINIMUM_SAMPLES,
            TRAILING_SILENCE_SAMPLES,
            VocabularyCorrector::new(hints.terms()),
        )
    }

    pub fn start_cohere_nano(
        hints: &HintsSnapshot,
        sample_rate: f64,
        options: StreamingTakeOptions,
    ) -> Result<Self, Failure> {
        let (corrector, _) = VocabularyCorrector::with_first_terms(hints.terms());
        Self::start_with_decoder(
            hints,
            sample_rate,
            options,
            "Cohere Transcribe 2 Nano",
            COHERE_NANO_MINIMUM_SAMPLES,
            0,
            Ok(corrector),
        )
    }

    fn start_with_decoder(
        hints: &HintsSnapshot,
        sample_rate: f64,
        options: StreamingTakeOptions,
        name: &str,
        minimum_samples: usize,
        trailing_silence_samples: usize,
        corrector: Result<VocabularyCorrector, Failure>,
    ) -> Result<Self, Failure> {
        if sample_rate != LOCAL_SAMPLE_RATE {
            return Err(Failure::sample_rate_mismatch(
                name,
                LOCAL_SAMPLE_RATE,
                sample_rate,
            ));
        }
        Ok(Self {
            language: options.languages.resolve(hints.language()),
            corrector: corrector?,
            join: options.join,
            blank_recovery: options.blank_recovery,
            minimum_samples,
            trailing_silence_samples,
            agreement: WordAgreement::new(),
            locked: String::new(),
            held: String::new(),
            committed: Some(CommittedWords::default()),
            window: 0..0,
            decoded_through: 0,
            queued: VecDeque::new(),
            preview_confidence: None,
            decoding: None,
            tokens_issued: 0,
            input: Input::Open,
        })
    }

    pub fn on_audio(&mut self, sample_count: usize) -> Vec<StreamingEffect> {
        let mut effects = Vec::new();
        if self.input == Input::Open {
            self.queued.push_back(sample_count);
            self.advance(&mut effects);
        }
        effects
    }

    pub fn end_audio(&mut self) -> Vec<StreamingEffect> {
        let mut effects = Vec::new();
        if self.input == Input::Open {
            self.input = Input::Ended;
            self.advance(&mut effects);
        }
        effects
    }

    pub fn on_decoded(
        &mut self,
        token: DecodeToken,
        outcome: DecodeOutcome,
        evidence: &SpeechEvidence,
    ) -> Vec<StreamingEffect> {
        let mut effects = Vec::new();
        let Some(decoding) = self.decoding.take_if(|decoding| decoding.token == token) else {
            return effects;
        };
        match (outcome.into_result(), decoding.pass) {
            (Err(failure), _) => self.finish(Completion::Failed(failure), &mut effects),
            (Ok(decode), Pass::Preview) => {
                self.fold(&decode, &mut effects);
                self.advance(&mut effects);
            }
            (Ok(decode), Pass::Tail) => {
                let completion = self.completion(&decode, evidence);
                self.finish(completion, &mut effects);
            }
        }
        effects
    }

    pub fn cancel(&mut self) -> Vec<StreamingEffect> {
        let mut effects = Vec::new();
        if self.input != Input::Finished {
            if let Some(decoding) = self.decoding.take() {
                effects.push(StreamingEffect::AbortDecode {
                    token: decoding.token,
                });
            }
            self.finish(Completion::Cancelled, &mut effects);
        }
        effects
    }

    fn advance(&mut self, effects: &mut Vec<StreamingEffect>) {
        while self.decoding.is_none()
            && let Some(sample_count) = self.queued.pop_front()
        {
            self.window.end += sample_count;
            let due = self.window.end - self.decoded_through >= CADENCE_SAMPLES;
            if due && seconds(self.window.len()) <= PREVIEW_BUDGET_SECONDS {
                self.decoded_through = self.window.end;
                self.decode(Pass::Preview, effects);
            }
        }
        if self.decoding.is_some() || self.input != Input::Ended {
            return;
        }
        if self.window.len() >= self.minimum_samples {
            self.decode(Pass::Tail, effects);
        } else {
            let transcript = self.settled(&self.held, &[], self.preview_confidence);
            self.finish(Completion::Transcribed(transcript), effects);
        }
    }

    fn decode(&mut self, pass: Pass, effects: &mut Vec<StreamingEffect>) {
        self.tokens_issued += 1;
        let token = DecodeToken(self.tokens_issued);
        self.decoding = Some(Decoding { token, pass });
        effects.push(StreamingEffect::Decode {
            token,
            samples: self.window.clone(),
            trailing_silence_samples: self.trailing_silence_samples,
            language: self.language.clone(),
        });
    }

    fn fold(&mut self, decode: &NativeDecode, effects: &mut Vec<StreamingEffect>) {
        let words = decode.words.as_deref().unwrap_or_default();
        let decoded_window = self.window.start..self.decoded_through;
        let mut commit = self.agreement.fold(words);
        if commit.is_none() && seconds(decoded_window.len()) >= HARD_MAX_COMMIT_SECONDS {
            commit = self.agreement.force_commit();
        }
        let shown = self.join.join([self.held.as_str(), decode.text.trim()]);
        self.preview_confidence = decode.confidence;
        if let Some(commit) = commit
            && self.lock(&commit, effects)
        {
            self.preview_confidence = None;
            let locked = self.transcript(
                self.locked.clone(),
                TranscriptState::Locked,
                decode.confidence,
            );
            effects.push(StreamingEffect::Update(locked));
        } else {
            let preview = self.transcript(
                self.render(&shown),
                TranscriptState::Preview,
                decode.confidence,
            );
            effects.push(StreamingEffect::Update(preview));
        }
    }

    fn lock(&mut self, commit: &Commit, effects: &mut Vec<StreamingEffect>) -> bool {
        let advance =
            ((commit.through_seconds * LOCAL_SAMPLE_RATE) as usize).min(self.window.len());
        if advance == 0 {
            return false;
        }
        let offset_seconds = seconds(self.window.start);
        self.window.start += advance;
        self.decoded_through = self.decoded_through.max(self.window.start);
        effects.push(StreamingEffect::DiscardAudio {
            before: self.window.start,
        });
        for word in &commit.words {
            self.join.append(&mut self.held, &word.text);
        }
        let seal = self.corrector.seal(&self.held);
        self.committed = self.committed.take().and_then(|committed| {
            self.commit_words(
                committed,
                &commit.words,
                offset_seconds,
                seal.remainder_start,
            )
        });
        self.held.drain(..seal.remainder_start);
        self.join.append(&mut self.locked, &seal.text);
        !seal.text.is_empty()
    }

    fn commit_words(
        &self,
        mut committed: CommittedWords,
        words: &[NativeWord],
        offset_seconds: f64,
        sealed_through: usize,
    ) -> Option<CommittedWords> {
        committed.held.extend(timed_words(words, offset_seconds)?);
        let sealed = locate_words(&self.held, &committed.held)?
            .partition_point(|span| span.end <= sealed_through);
        let sealed: Vec<TimedWord> = committed.held.drain(..sealed).collect();
        let locked = self
            .corrector
            .correct_words(&self.held[..sealed_through], &sealed)?;
        committed.locked.extend(locked);
        Some(committed)
    }

    fn render(&self, tentative: &str) -> String {
        let corrected = self.corrector.correct(tentative);
        self.join.join([self.locked.as_str(), &corrected])
    }

    fn completion(&self, decode: &NativeDecode, evidence: &SpeechEvidence) -> Completion {
        let tail = decode.text.trim();
        let suspicious =
            classify_blank(tail, evidence, &self.blank_recovery) == BlankVerdict::Suspicious;
        if !suspicious {
            let spoken = self.join.join([self.held.as_str(), tail]);
            let words = decode.words.as_deref().unwrap_or_default();
            return Completion::Transcribed(self.settled(&spoken, words, decode.confidence));
        }
        let recognized = self.render(&self.held);
        if recognized.is_empty() {
            return Completion::Failed(suspicious_blank());
        }
        let segments = vec![
            Segment {
                index: 0,
                start_seconds: 0.0,
                end_seconds: seconds(self.window.start),
                outcome: SegmentOutcome::Transcribed {
                    text: recognized,
                    language: self.language.clone(),
                },
            },
            Segment {
                index: 1,
                start_seconds: seconds(self.window.start),
                end_seconds: seconds(self.window.end),
                outcome: SegmentOutcome::Failed(suspicious_blank()),
            },
        ];
        Completion::Transcribed(Transcript {
            words: self.final_words(&self.held, &[]),
            ..final_transcript(segments, self.join)
        })
    }

    fn settled(&self, spoken: &str, tail: &[NativeWord], confidence: Option<f32>) -> Transcript {
        Transcript {
            words: self.final_words(spoken, tail),
            ..self.transcript(self.render(spoken), TranscriptState::Final, confidence)
        }
    }

    fn final_words(&self, spoken: &str, tail: &[NativeWord]) -> Option<Vec<TimedWord>> {
        let committed = self.committed.as_ref()?;
        let mut heard = committed.held.clone();
        heard.extend(timed_words(tail, seconds(self.window.start))?);
        let mut words = committed.locked.clone();
        words.extend(self.corrector.correct_words(spoken, &heard)?);
        (!words.is_empty()).then_some(words)
    }

    fn transcript(
        &self,
        text: String,
        state: TranscriptState,
        confidence: Option<f32>,
    ) -> Transcript {
        Transcript {
            text,
            state,
            language: self.language.clone(),
            confidence,
            words: None,
            segments: None,
        }
    }

    fn finish(&mut self, completion: Completion, effects: &mut Vec<StreamingEffect>) {
        self.input = Input::Finished;
        self.queued.clear();
        effects.push(StreamingEffect::Finish(completion));
    }
}

fn seconds(samples: usize) -> f64 {
    samples as f64 / LOCAL_SAMPLE_RATE
}
