use std::collections::HashSet;

use crate::blank::{BlankRecovery, BlankVerdict, SpeechEvidence, classify_blank, suspicious_blank};
use crate::failure::{Failure, code};
use crate::hints::{HintsSnapshot, LanguageSupport, PromptTerms, compose_prompt};
use crate::segments::{peak, silence_floor};
use crate::text::lowercased;
use crate::timing::timed_words;
use crate::transcript::{
    Completion, LOCAL_SAMPLE_RATE, NativeDecode, TimeSpan, Transcript, TranscriptState,
};
use crate::vocabulary::VocabularyCorrector;

pub const TRAILING_SILENCE_SAMPLES: usize = 16_000;

pub(crate) const PARAKEET_MINIMUM_SAMPLES: usize = 4_800;

const ECHO_MINIMUM_TERMS: usize = 4;
const ECHO_TRANSCRIPT_SHARE: f64 = 0.9;
const ECHO_GLOSSARY_SHARE: f64 = 0.7;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LocalEngine {
    Parakeet { languages: LanguageSupport },
    WhisperKit,
    Cohere { languages: LanguageSupport },
    CohereNano { languages: LanguageSupport },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecodeRequest {
    pub language: Option<String>,
    pub prompt: Option<String>,
    pub trailing_silence_samples: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub enum DecodeOutcome {
    Decoded(NativeDecode),
    Failed(Failure),
    Cancelled,
}

impl DecodeOutcome {
    pub(crate) fn into_result(self) -> Result<NativeDecode, Failure> {
        match self {
            DecodeOutcome::Decoded(decode) => Ok(decode),
            DecodeOutcome::Failed(failure) => Err(failure),
            DecodeOutcome::Cancelled => Err(Failure::unexpected_cancellation("the local model")),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum BatchStep {
    Decode(DecodeRequest),
    Finish(Completion),
}

#[derive(Debug)]
pub struct BatchTake {
    request: DecodeRequest,
    terms: Vec<String>,
    corrector: VocabularyCorrector,
    ignored_terms: usize,
    blank_recovery: BlankRecovery,
}

impl BatchTake {
    pub fn start(
        engine: &LocalEngine,
        hints: &HintsSnapshot,
        sample_count: usize,
        sample_rate: f64,
        blank_recovery: BlankRecovery,
    ) -> Result<(Self, DecodeRequest), Failure> {
        let name = match engine {
            LocalEngine::Parakeet { .. } => "Parakeet",
            LocalEngine::WhisperKit => "WhisperKit",
            LocalEngine::Cohere { .. } => "Cohere Transcribe",
            LocalEngine::CohereNano { .. } => "Cohere Transcribe 2 Nano",
        };
        if sample_rate != LOCAL_SAMPLE_RATE {
            return Err(Failure::sample_rate_mismatch(
                name,
                LOCAL_SAMPLE_RATE,
                sample_rate,
            ));
        }
        let mut ignored_terms = 0;
        let (languages, corrector) = match engine {
            LocalEngine::Parakeet { languages } => {
                if sample_count < PARAKEET_MINIMUM_SAMPLES {
                    return Err(too_short(name, sample_count));
                }
                (languages.clone(), VocabularyCorrector::new(hints.terms())?)
            }
            LocalEngine::WhisperKit => (LanguageSupport::any(), VocabularyCorrector::new(&[])?),
            LocalEngine::Cohere { languages } | LocalEngine::CohereNano { languages } => {
                let (corrector, ignored) = VocabularyCorrector::with_first_terms(hints.terms());
                ignored_terms = ignored;
                (languages.clone(), corrector)
            }
        };
        let request = DecodeRequest {
            language: languages.resolve(hints.language()),
            prompt: match engine {
                LocalEngine::WhisperKit => compose_prompt(hints, PromptTerms::Include, None),
                LocalEngine::Parakeet { .. }
                | LocalEngine::Cohere { .. }
                | LocalEngine::CohereNano { .. } => None,
            },
            trailing_silence_samples: match engine {
                LocalEngine::Parakeet { .. } => TRAILING_SILENCE_SAMPLES,
                LocalEngine::WhisperKit
                | LocalEngine::Cohere { .. }
                | LocalEngine::CohereNano { .. } => 0,
            },
        };
        let take = Self {
            request: request.clone(),
            terms: hints.terms().to_vec(),
            corrector,
            ignored_terms,
            blank_recovery,
        };
        Ok((take, request))
    }

    pub fn ignored_terms(&self) -> usize {
        self.ignored_terms
    }

    pub fn on_decoded(
        &mut self,
        outcome: DecodeOutcome,
        samples: &[f32],
        evidence: &SpeechEvidence,
    ) -> BatchStep {
        let decode = match outcome.into_result() {
            Ok(decode) => decode,
            Err(failure) => return BatchStep::Finish(Completion::Failed(failure)),
        };
        if self.request.prompt.is_some() && lost_speech(&decode, samples) {
            self.request.prompt = None;
            return BatchStep::Decode(self.request.clone());
        }
        BatchStep::Finish(match self.transcript(decode, evidence) {
            Ok(transcript) => Completion::Transcribed(transcript),
            Err(failure) => Completion::Failed(failure),
        })
    }

    fn transcript(
        &self,
        decode: NativeDecode,
        evidence: &SpeechEvidence,
    ) -> Result<Transcript, Failure> {
        let raw = decode.text.trim();
        if classify_blank(raw, evidence, &self.blank_recovery) == BlankVerdict::Suspicious {
            return Err(suspicious_blank());
        }
        if let Some(prompt) = &self.request.prompt
            && is_prompt_echo(raw, prompt, &self.terms)
        {
            return Err(Failure::new(
                code::PROMPT_ECHO,
                "transcript matched the vocabulary prompt; treating as no speech",
            ));
        }
        let words = decode
            .words
            .as_deref()
            .and_then(|words| timed_words(words, 0.0))
            .and_then(|words| self.corrector.correct_words(raw, &words))
            .filter(|words| !words.is_empty());
        Ok(Transcript {
            text: self.corrector.correct(raw),
            state: TranscriptState::Final,
            language: decode.language.or_else(|| self.request.language.clone()),
            confidence: decode.confidence,
            words,
            segments: None,
        })
    }
}

fn too_short(engine: &str, sample_count: usize) -> Failure {
    Failure::new(
        code::AUDIO_TOO_SHORT,
        format!(
            "{engine} needs at least {:.1} s of audio; this take is {:.2} s.",
            PARAKEET_MINIMUM_SAMPLES as f64 / LOCAL_SAMPLE_RATE,
            sample_count as f64 / LOCAL_SAMPLE_RATE
        ),
    )
}

fn lost_speech(decode: &NativeDecode, samples: &[f32]) -> bool {
    decode
        .textless_spans
        .iter()
        .flatten()
        .any(|span| span_peak(samples, span).is_none_or(|peak| peak >= silence_floor()))
}

fn span_peak(samples: &[f32], span: &TimeSpan) -> Option<f32> {
    let first = (span.start_seconds * LOCAL_SAMPLE_RATE).floor().max(0.0) as usize;
    let last = (span.end_seconds * LOCAL_SAMPLE_RATE).ceil().max(0.0) as usize;
    samples
        .get(first..last.min(samples.len()))
        .filter(|span| !span.is_empty())
        .map(peak)
}

pub fn is_prompt_echo(transcript: &str, prompt: &str, terms: &[String]) -> bool {
    if terms.len() < ECHO_MINIMUM_TERMS {
        return false;
    }
    let transcript = normalized(transcript);
    let prompt = normalized(prompt);
    if !prompt.is_empty() && transcript == prompt {
        return true;
    }
    let spoken: HashSet<&str> = transcript
        .split(' ')
        .filter(|word| !word.is_empty())
        .collect();
    let glossary: HashSet<String> = terms
        .iter()
        .map(|term| normalized(term))
        .filter(|term| !term.is_empty())
        .collect();
    if spoken.is_empty() || glossary.is_empty() {
        return false;
    }
    let shared = spoken
        .iter()
        .filter(|word| glossary.contains(**word))
        .count() as f64;
    shared / spoken.len() as f64 >= ECHO_TRANSCRIPT_SHARE
        && shared / glossary.len() as f64 >= ECHO_GLOSSARY_SHARE
}

fn normalized(text: &str) -> String {
    lowercased(&text.split_whitespace().collect::<Vec<_>>().join(" "))
}
