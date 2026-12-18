use std::ops::{Range, RangeInclusive};

use crate::blank::{BlankRecovery, BlankVerdict, SpeechEvidence, classify_blank, suspicious_blank};
use crate::cloud::{CloudRoute, ProviderText, UploadRequest};
use crate::failure::{Failure, code};
use crate::hints::HintsSnapshot;
use crate::join::JoinStyle;
use crate::payload::AudioFormat;
use crate::retry::{AttemptFailure, ends_take, retry_wait};
use crate::segments::{assemble, peak, plan_segments, silence_floor, time_range};
use crate::transcript::{Completion, Segment, SegmentOutcome, Transcript, TranscriptState};
use crate::transport::{AttemptOutcome, upload_timeout_seconds};

pub const MAX_CONCURRENT_SEGMENTS: usize = 4;

const UPLOAD_SAMPLE_RATES: RangeInclusive<f64> = 1.0..=u32::MAX as f64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AttemptId {
    pub part: usize,
    pub number: u32,
}

#[derive(Debug, Clone, PartialEq)]
pub enum CloudEffect {
    Encode {
        attempt: AttemptId,
        samples: Range<usize>,
        format: AudioFormat,
    },
    Send {
        attempt: AttemptId,
        request: UploadRequest,
        timeout_seconds: u64,
    },
    Wait {
        attempt: AttemptId,
        seconds: f64,
    },
    Abort {
        attempt: AttemptId,
    },
    ReleasePayload {
        part: usize,
    },
    Finish(Completion),
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CloudTakeOptions {
    pub compress: bool,
    pub credential_available: bool,
    pub join: JoinStyle,
    pub blank_recovery: BlankRecovery,
}

#[derive(Debug)]
pub struct CloudTake {
    route: CloudRoute,
    hints: HintsSnapshot,
    options: CloudTakeOptions,
    sample_rate: f64,
    parts: Vec<Part>,
    finished: bool,
}

#[derive(Debug)]
struct Part {
    samples: Range<usize>,
    stage: Stage,
    payload: Option<Payload>,
}

#[derive(Debug, Clone, Copy)]
struct Payload {
    format: AudioFormat,
    bytes: u64,
}

#[derive(Debug)]
enum Stage {
    Queued,
    Encoding { number: u32, format: AudioFormat },
    Sending { number: u32 },
    Waiting { number: u32 },
    Settled(SegmentOutcome),
}

impl Stage {
    fn active_attempt(&self) -> Option<u32> {
        match self {
            Stage::Encoding { number, .. }
            | Stage::Sending { number }
            | Stage::Waiting { number } => Some(*number),
            Stage::Queued | Stage::Settled(_) => None,
        }
    }
}

impl CloudTake {
    pub fn start(
        route: CloudRoute,
        hints: HintsSnapshot,
        samples: &[f32],
        sample_rate: f64,
        options: CloudTakeOptions,
    ) -> Result<(Self, Vec<CloudEffect>), Failure> {
        if route.requires_key() && !options.credential_available {
            return Err(Failure::new(
                code::MISSING_API_KEY,
                format!("no API key for {}; supply one to transcribe", route.name()),
            ));
        }
        if let Some(required) = route.required_sample_rate()
            && sample_rate != required
        {
            return Err(Failure::sample_rate_mismatch(
                route.name(),
                required,
                sample_rate,
            ));
        }
        if !UPLOAD_SAMPLE_RATES.contains(&sample_rate) {
            return Err(Failure::new(
                code::SAMPLE_RATE_MISMATCH,
                format!(
                    "{} uploads take audio from {} to {} Hz; this take is at {sample_rate} Hz. \
                     Resample before transcribing.",
                    route.name(),
                    UPLOAD_SAMPLE_RATES.start(),
                    UPLOAD_SAMPLE_RATES.end()
                ),
            ));
        }
        let ranges = plan_segments(samples, sample_rate, route.segment_seconds());
        let segmented = ranges.len() > 1;
        let parts = ranges
            .into_iter()
            .map(|range| {
                let silent = segmented && peak(&samples[range.clone()]) < silence_floor();
                Part {
                    samples: range,
                    stage: if silent {
                        Stage::Settled(SegmentOutcome::SkippedSilent)
                    } else {
                        Stage::Queued
                    },
                    payload: None,
                }
            })
            .collect();
        let mut take = Self {
            route,
            hints,
            options,
            sample_rate,
            parts,
            finished: false,
        };
        let mut effects = Vec::new();
        take.advance(&mut effects);
        Ok((take, effects))
    }

    pub fn on_encoded(
        &mut self,
        attempt: AttemptId,
        encoded_bytes: Result<u64, String>,
    ) -> Vec<CloudEffect> {
        let mut effects = Vec::new();
        let Some(format) = self.encoding_format(attempt) else {
            return effects;
        };
        match encoded_bytes {
            Ok(bytes) => {
                self.parts[attempt.part].payload = Some(Payload { format, bytes });
                match self.over_ceiling(attempt.part, bytes) {
                    Some(failure) => {
                        self.fail(
                            attempt,
                            AttemptFailure::final_attempt(failure),
                            0.0,
                            &mut effects,
                        );
                    }
                    None => self.send(attempt, &mut effects),
                }
            }
            Err(_) if format == AudioFormat::AacM4a => {
                self.encode(attempt, AudioFormat::Wav, &mut effects);
            }
            Err(detail) => {
                let failure = Failure::new(
                    code::UPLOAD_ENCODING_FAILED,
                    "the audio could not be encoded for upload",
                )
                .with_underlying(Some(detail));
                self.fail(
                    attempt,
                    AttemptFailure::final_attempt(failure),
                    0.0,
                    &mut effects,
                );
            }
        }
        effects
    }

    pub fn on_outcome(
        &mut self,
        attempt: AttemptId,
        outcome: AttemptOutcome,
        evidence: &SpeechEvidence,
        jitter: f64,
    ) -> Vec<CloudEffect> {
        let mut effects = Vec::new();
        if !self.is_sending(attempt) {
            return effects;
        }
        let endpoint = self.route.endpoint().redacted();
        let upload_bytes = self.parts[attempt.part]
            .payload
            .map_or(0, |payload| payload.bytes);
        let answered = outcome.into_body(&endpoint, upload_bytes).and_then(|body| {
            self.route
                .parse_response(&body)
                .and_then(|response| self.accepted(response, evidence))
                .map_err(AttemptFailure::final_attempt)
        });
        match answered {
            Ok(response) => self.settle(
                attempt.part,
                SegmentOutcome::Transcribed {
                    text: response.text,
                    language: response.language,
                },
                &mut effects,
            ),
            Err(failed) => self.fail(attempt, failed, jitter, &mut effects),
        }
        effects
    }

    pub fn on_wait_elapsed(&mut self, attempt: AttemptId) -> Vec<CloudEffect> {
        let mut effects = Vec::new();
        let waiting = matches!(
            self.stage(attempt.part),
            Some(Stage::Waiting { number }) if *number == attempt.number
        );
        if waiting {
            let next = AttemptId {
                part: attempt.part,
                number: attempt.number + 1,
            };
            self.send(next, &mut effects);
        }
        effects
    }

    pub fn cancel(&mut self) -> Vec<CloudEffect> {
        let mut effects = Vec::new();
        if !self.finished {
            self.finish(Completion::Cancelled, &mut effects);
        }
        effects
    }

    fn stage(&self, part: usize) -> Option<&Stage> {
        if self.finished {
            return None;
        }
        self.parts.get(part).map(|part| &part.stage)
    }

    fn encoding_format(&self, attempt: AttemptId) -> Option<AudioFormat> {
        match self.stage(attempt.part)? {
            Stage::Encoding { number, format } if *number == attempt.number => Some(*format),
            _ => None,
        }
    }

    fn is_sending(&self, attempt: AttemptId) -> bool {
        matches!(
            self.stage(attempt.part),
            Some(Stage::Sending { number }) if *number == attempt.number
        )
    }

    fn accepted(
        &self,
        response: ProviderText,
        evidence: &SpeechEvidence,
    ) -> Result<ProviderText, Failure> {
        match classify_blank(&response.text, evidence, &self.options.blank_recovery) {
            BlankVerdict::HasText | BlankVerdict::AcceptedBlank => Ok(response),
            BlankVerdict::Suspicious => Err(suspicious_blank()),
        }
    }

    fn over_ceiling(&self, part: usize, bytes: u64) -> Option<Failure> {
        let ceiling = self.route.upload_byte_ceiling()?;
        (bytes > ceiling).then(|| {
            let seconds = self.parts[part].samples.len() as f64 / self.sample_rate;
            Failure::new(
                code::UPLOAD_TOO_LARGE,
                format!(
                    "{} accepts at most {ceiling} bytes per upload; this take is {bytes} bytes \
                     ({seconds:.0} s). Record a shorter take or switch to a provider with a \
                     higher ceiling.",
                    self.route.name()
                ),
            )
        })
    }

    fn encode(&mut self, attempt: AttemptId, format: AudioFormat, effects: &mut Vec<CloudEffect>) {
        let part = &mut self.parts[attempt.part];
        part.stage = Stage::Encoding {
            number: attempt.number,
            format,
        };
        effects.push(CloudEffect::Encode {
            attempt,
            samples: part.samples.clone(),
            format,
        });
    }

    fn send(&mut self, attempt: AttemptId, effects: &mut Vec<CloudEffect>) {
        let Some(payload) = self.parts[attempt.part].payload else {
            return;
        };
        self.parts[attempt.part].stage = Stage::Sending {
            number: attempt.number,
        };
        effects.push(CloudEffect::Send {
            attempt,
            request: self.route.request(
                &self.hints,
                payload.format,
                self.options.credential_available,
            ),
            timeout_seconds: upload_timeout_seconds(payload.bytes),
        });
    }

    fn fail(
        &mut self,
        attempt: AttemptId,
        failed: AttemptFailure,
        jitter: f64,
        effects: &mut Vec<CloudEffect>,
    ) {
        let only_part = self.parts.len() == 1;
        let terminal_refusal = ends_take(&failed.failure);
        let retryable_rate_limit =
            failed.failure.http_status() == Some(429) && failed.failure.retryable == Some(true);
        if !terminal_refusal
            && (!only_part || retryable_rate_limit)
            && let Some(seconds) = retry_wait(&failed, attempt.number, jitter)
        {
            self.parts[attempt.part].stage = Stage::Waiting {
                number: attempt.number,
            };
            effects.push(CloudEffect::Wait { attempt, seconds });
        } else if only_part || terminal_refusal {
            self.parts[attempt.part].stage =
                Stage::Settled(SegmentOutcome::Failed(failed.failure.clone()));
            let failure = if only_part {
                failed.failure
            } else {
                self.naming_part(attempt.part, failed.failure)
            };
            self.finish(Completion::Failed(failure), effects);
        } else {
            self.settle(
                attempt.part,
                SegmentOutcome::Failed(failed.failure),
                effects,
            );
        }
    }

    fn naming_part(&self, part: usize, mut failure: Failure) -> Failure {
        let (start, end) = self.span_seconds(part);
        failure.message = format!(
            "Part {} of {} ({}): {}",
            part + 1,
            self.parts.len(),
            time_range(start, end),
            failure.message
        );
        failure
    }

    fn span_seconds(&self, part: usize) -> (f64, f64) {
        let samples = &self.parts[part].samples;
        (
            samples.start as f64 / self.sample_rate,
            samples.end as f64 / self.sample_rate,
        )
    }

    fn settle(&mut self, part: usize, outcome: SegmentOutcome, effects: &mut Vec<CloudEffect>) {
        self.parts[part].stage = Stage::Settled(outcome);
        self.release(part, effects);
        self.advance(effects);
    }

    fn release(&mut self, part: usize, effects: &mut Vec<CloudEffect>) {
        if self.parts[part].payload.take().is_some() {
            effects.push(CloudEffect::ReleasePayload { part });
        }
    }

    fn advance(&mut self, effects: &mut Vec<CloudEffect>) {
        let mut active = self
            .parts
            .iter()
            .filter(|part| part.stage.active_attempt().is_some())
            .count();
        while active < MAX_CONCURRENT_SEGMENTS
            && let Some(part) = self
                .parts
                .iter()
                .position(|part| matches!(part.stage, Stage::Queued))
        {
            let format = self.route.audio_format(
                self.parts[part].samples.len(),
                self.sample_rate,
                self.options.compress,
            );
            self.encode(AttemptId { part, number: 1 }, format, effects);
            active += 1;
        }
        if active == 0 {
            let completion = self.completion();
            self.finish(completion, effects);
        }
    }

    fn completion(&self) -> Completion {
        let settled = self.parts.iter().filter_map(|part| match &part.stage {
            Stage::Settled(outcome) => Some(outcome.clone()),
            _ => None,
        });
        if self.parts.len() == 1
            && let Some(SegmentOutcome::Transcribed { text, language }) = settled.clone().next()
        {
            return Completion::Transcribed(Transcript {
                text,
                state: TranscriptState::Final,
                language,
                confidence: None,
                words: None,
                segments: None,
            });
        }
        let segments = settled
            .enumerate()
            .map(|(index, outcome)| {
                let (start_seconds, end_seconds) = self.span_seconds(index);
                Segment {
                    index,
                    start_seconds,
                    end_seconds,
                    outcome,
                }
            })
            .collect();
        assemble(segments, self.options.join)
    }

    fn finish(&mut self, completion: Completion, effects: &mut Vec<CloudEffect>) {
        self.finished = true;
        for part in 0..self.parts.len() {
            if let Some(number) = self.parts[part].stage.active_attempt() {
                effects.push(CloudEffect::Abort {
                    attempt: AttemptId { part, number },
                });
            }
            self.release(part, effects);
        }
        effects.push(CloudEffect::Finish(completion));
    }
}
