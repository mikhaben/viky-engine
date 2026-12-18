use viky_stt::{
    BatchStep, BatchTake, CloudEffect, CloudTake, Completion, DecodeRequest, DecodeToken,
    DetectorId, RealtimeEffect, RealtimeTake, StreamingEffect, StreamingTake,
};

use super::abi::*;
use super::decode::{self, Decoded};
use super::registry::Refusal;
use crate::decode::{InvalidInput, required_text, span};

pub(super) enum Effect {
    Batch {
        step: BatchStep,
        sample_count: usize,
    },
    Streaming(StreamingEffect),
    Cloud(CloudEffect),
    Realtime(RealtimeEffect),
    Rejected(viky_stt::Failure),
    Poisoned,
}

impl Effect {
    pub(super) fn decode(request: DecodeRequest, sample_count: usize) -> Self {
        Effect::Batch {
            step: BatchStep::Decode(request),
            sample_count,
        }
    }

    fn finishes(&self) -> bool {
        match self {
            Effect::Batch { step, .. } => matches!(step, BatchStep::Finish(_)),
            Effect::Streaming(effect) => matches!(effect, StreamingEffect::Finish(_)),
            Effect::Cloud(effect) => matches!(effect, CloudEffect::Finish(_)),
            Effect::Realtime(effect) => matches!(effect, RealtimeEffect::Finish(_)),
            Effect::Rejected(_) | Effect::Poisoned => true,
        }
    }
}

pub(super) enum Reducer {
    Batch {
        take: BatchTake,
        sample_count: usize,
    },
    Streaming(StreamingTake),
    Cloud(CloudTake),
    Realtime(RealtimeTake),
}

pub(super) struct Recognition {
    reducer: Reducer,
    detector: Option<DetectorId>,
    is_finished: bool,
}

impl Recognition {
    pub(super) fn new(reducer: Reducer, detector: Option<DetectorId>) -> Self {
        Self {
            reducer,
            detector,
            is_finished: false,
        }
    }

    pub(super) fn started(mut self, effects: &[Effect]) -> Self {
        self.is_finished = effects.iter().any(Effect::finishes);
        self
    }

    pub(super) unsafe fn step(&mut self, raw: &VeRecognitionInput) -> Result<Vec<Effect>, Refusal> {
        if self.is_finished {
            return Err(Refusal::Closed);
        }
        let effects = unsafe { self.reduce(raw) }.map_err(|InvalidInput| Refusal::InvalidInput)?;
        self.is_finished = effects.iter().any(Effect::finishes);
        Ok(effects)
    }

    unsafe fn reduce(&mut self, raw: &VeRecognitionInput) -> Decoded<Vec<Effect>> {
        let evidence = decode::evidence(raw.evidence, self.detector.as_ref())?;
        Ok(match &mut self.reducer {
            Reducer::Batch { take, sample_count } => {
                let step = if raw.tag == VE_STT_INPUT_CANCEL {
                    BatchStep::Finish(Completion::Cancelled)
                } else {
                    let outcome = unsafe { decode::decode_outcome(raw) }?;
                    let samples = unsafe { span(raw.samples.data, raw.samples.count) }?;
                    take.on_decoded(outcome, samples, &evidence)
                };
                vec![Effect::Batch {
                    step,
                    sample_count: *sample_count,
                }]
            }
            Reducer::Streaming(take) => {
                let effects = match raw.tag {
                    VE_STT_INPUT_AUDIO => take.on_audio(decode::count(raw.count)?),
                    VE_STT_INPUT_AUDIO_ENDED => take.end_audio(),
                    VE_STT_INPUT_CANCEL => take.cancel(),
                    _ => {
                        let outcome = unsafe { decode::decode_outcome(raw) }?;
                        take.on_decoded(DecodeToken(raw.operation), outcome, &evidence)
                    }
                };
                effects.into_iter().map(Effect::Streaming).collect()
            }
            Reducer::Cloud(take) => {
                let attempt = decode::attempt(raw)?;
                let effects = match raw.tag {
                    VE_STT_INPUT_ENCODED => take.on_encoded(attempt, Ok(raw.count)),
                    VE_STT_INPUT_ENCODE_FAILED => {
                        take.on_encoded(attempt, Err(unsafe { required_text(raw.text) }?))
                    }
                    VE_STT_INPUT_WAIT_ELAPSED => take.on_wait_elapsed(attempt),
                    VE_STT_INPUT_CANCEL => take.cancel(),
                    _ => {
                        let outcome = unsafe { decode::attempt_outcome(raw) }?;
                        take.on_outcome(attempt, outcome, &evidence, raw.jitter)
                    }
                };
                effects.into_iter().map(Effect::Cloud).collect()
            }
            Reducer::Realtime(take) => {
                let effects = match raw.tag {
                    VE_STT_INPUT_PCM16 => take
                        .append_pcm16(unsafe { decode::bytes(raw) }?)
                        .map_err(|_| InvalidInput)?,
                    VE_STT_INPUT_AUDIO_ENDED => take.end_audio().map_err(|_| InvalidInput)?,
                    VE_STT_INPUT_TEXT_FRAME => {
                        take.on_text_frame(&unsafe { required_text(raw.text) }?)
                    }
                    VE_STT_INPUT_TRANSPORT_FAILED => {
                        take.on_transport_failure(&unsafe { required_text(raw.text) }?)
                    }
                    VE_STT_INPUT_CANCEL => take.cancel(),
                    _ => return Err(InvalidInput),
                };
                effects.into_iter().map(Effect::Realtime).collect()
            }
        })
    }
}
