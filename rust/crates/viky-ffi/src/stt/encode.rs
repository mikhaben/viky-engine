use std::ops::Range;

use viky_core::{EngineFailure, ModuleKind, Transcript};
use viky_stt::{
    AttemptId, AudioFormat, BatchStep, CloudEffect, Completion, CredentialHeader, DecodeRequest,
    RealtimeEffect, StreamingEffect, UploadRequest,
};

use super::abi::*;
use super::take::Effect;
use crate::encode::BatchStorage;

pub(super) struct OwnedEffects {
    effects: *const VeRecognitionEffect,
    count: u64,
    _storage: BatchStorage,
}

impl OwnedEffects {
    pub(super) fn encode(effects: Vec<Effect>) -> Self {
        let mut storage = BatchStorage::default();
        let records: Vec<VeRecognitionEffect> = effects
            .into_iter()
            .map(|effect| record(&mut storage, effect))
            .collect();
        let count = records.len() as u64;
        let effects = storage.keep(records);
        Self {
            effects,
            count,
            _storage: storage,
        }
    }

    pub(super) fn into_raw(self) -> VeRecognitionBatch {
        if self.count == 0 {
            return VeRecognitionBatch::EMPTY;
        }
        VeRecognitionBatch {
            effects: self.effects,
            count: self.count,
            storage: Box::into_raw(Box::new(self)).cast(),
        }
    }

    pub(super) unsafe fn release(batch: VeRecognitionBatch) {
        if !batch.storage.is_null() {
            drop(unsafe { Box::from_raw(batch.storage.cast::<OwnedEffects>()) });
        }
    }
}

pub(super) fn bytes(data: Vec<u8>) -> VeRecognitionBytes {
    let data = Box::new(data);
    VeRecognitionBytes {
        data: data.as_ptr(),
        count: data.len() as u64,
        storage: Box::into_raw(data).cast(),
    }
}

pub(super) unsafe fn release_bytes(bytes: VeRecognitionBytes) {
    if !bytes.storage.is_null() {
        drop(unsafe { Box::from_raw(bytes.storage.cast::<Vec<u8>>()) });
    }
}

fn record(storage: &mut BatchStorage, effect: Effect) -> VeRecognitionEffect {
    match effect {
        Effect::Batch { step, sample_count } => match step {
            BatchStep::Decode(request) => batch_decode(storage, request, sample_count),
            BatchStep::Finish(completion) => finish(storage, completion),
        },
        Effect::Streaming(effect) => streaming(storage, effect),
        Effect::Cloud(effect) => cloud(storage, effect),
        Effect::Realtime(effect) => realtime(storage, effect),
        Effect::Rejected(failure) => finish(storage, Completion::Failed(failure)),
        Effect::Poisoned => failed(
            storage,
            EngineFailure::fatal(
                ModuleKind::Stt,
                "stt-recognition-poisoned",
                "the recognition take hit an internal error and cannot continue",
            ),
        ),
    }
}

fn batch_decode(
    storage: &mut BatchStorage,
    request: DecodeRequest,
    sample_count: usize,
) -> VeRecognitionEffect {
    VeRecognitionEffect {
        trailing_silence: request.trailing_silence_samples as u64,
        language: storage.optional_text(request.language),
        prompt: storage.optional_text(request.prompt),
        ..sampled(VE_STT_EFFECT_DECODE, &(0..sample_count))
    }
}

fn streaming(storage: &mut BatchStorage, effect: StreamingEffect) -> VeRecognitionEffect {
    match effect {
        StreamingEffect::Decode {
            token,
            samples,
            trailing_silence_samples,
            language,
        } => VeRecognitionEffect {
            operation: token.0,
            trailing_silence: trailing_silence_samples as u64,
            language: storage.optional_text(language),
            ..sampled(VE_STT_EFFECT_DECODE, &samples)
        },
        StreamingEffect::AbortDecode { token } => VeRecognitionEffect {
            operation: token.0,
            ..VeRecognitionEffect::tagged(VE_STT_EFFECT_ABORT_DECODE)
        },
        StreamingEffect::DiscardAudio { before } => {
            sampled(VE_STT_EFFECT_DISCARD_AUDIO, &(0..before))
        }
        StreamingEffect::Update(transcript) => update(storage, transcript),
        StreamingEffect::Finish(completion) => finish(storage, completion),
    }
}

fn cloud(storage: &mut BatchStorage, effect: CloudEffect) -> VeRecognitionEffect {
    match effect {
        CloudEffect::Encode {
            attempt,
            samples,
            format,
        } => VeRecognitionEffect {
            part: attempt.part as u32,
            number: attempt.number,
            format: audio_format(format),
            ..sampled(VE_STT_EFFECT_ENCODE, &samples)
        },
        CloudEffect::Send {
            attempt,
            request,
            timeout_seconds,
        } => send(storage, attempt, request, timeout_seconds),
        CloudEffect::Wait { attempt, seconds } => VeRecognitionEffect {
            seconds,
            ..attempted(VE_STT_EFFECT_WAIT, attempt)
        },
        CloudEffect::Abort { attempt } => attempted(VE_STT_EFFECT_ABORT_ATTEMPT, attempt),
        CloudEffect::ReleasePayload { part } => VeRecognitionEffect {
            part: part as u32,
            ..VeRecognitionEffect::tagged(VE_STT_EFFECT_RELEASE_PAYLOAD)
        },
        CloudEffect::Finish(completion) => finish(storage, completion),
    }
}

fn send(
    storage: &mut BatchStorage,
    attempt: AttemptId,
    request: UploadRequest,
    timeout_seconds: u64,
) -> VeRecognitionEffect {
    let fields: Vec<VeRecognitionField> = request
        .fields
        .iter()
        .map(|field| VeRecognitionField {
            name: storage.text(field.name().to_owned()),
            value: storage.text(field.value().to_owned()),
        })
        .collect();
    VeRecognitionEffect {
        format: audio_format(request.format),
        credential: credential(request.credential),
        seconds: timeout_seconds as f64,
        text: storage.text(request.endpoint.url()),
        field_count: fields.len() as u64,
        fields: storage.keep(fields),
        ..attempted(VE_STT_EFFECT_SEND, attempt)
    }
}

fn realtime(storage: &mut BatchStorage, effect: RealtimeEffect) -> VeRecognitionEffect {
    match effect {
        RealtimeEffect::Open {
            url,
            credential: header,
            sample_rate,
        } => VeRecognitionEffect {
            credential: credential(Some(header)),
            sample_rate,
            text: storage.text(url.to_owned()),
            ..VeRecognitionEffect::tagged(VE_STT_EFFECT_OPEN)
        },
        RealtimeEffect::SendText(frame) => VeRecognitionEffect {
            text: storage.text(frame),
            ..VeRecognitionEffect::tagged(VE_STT_EFFECT_SEND_TEXT)
        },
        RealtimeEffect::StartAudio => VeRecognitionEffect::tagged(VE_STT_EFFECT_START_AUDIO),
        RealtimeEffect::Update(transcript) => update(storage, transcript),
        RealtimeEffect::Close => VeRecognitionEffect::tagged(VE_STT_EFFECT_CLOSE),
        RealtimeEffect::Finish(completion) => finish(storage, completion),
    }
}

fn update(storage: &mut BatchStorage, heard: viky_stt::Transcript) -> VeRecognitionEffect {
    with_transcript(
        storage,
        VeRecognitionEffect::tagged(VE_STT_EFFECT_UPDATE),
        heard,
    )
}

fn finish(storage: &mut BatchStorage, completion: Completion) -> VeRecognitionEffect {
    match completion {
        Completion::Transcribed(heard) => with_transcript(
            storage,
            VeRecognitionEffect {
                completion: VE_STT_COMPLETION_TRANSCRIBED,
                ..VeRecognitionEffect::tagged(VE_STT_EFFECT_FINISH)
            },
            heard,
        ),
        Completion::Failed(reason) => failed(storage, reason.into()),
        Completion::Cancelled => VeRecognitionEffect {
            completion: VE_STT_COMPLETION_CANCELLED,
            ..VeRecognitionEffect::tagged(VE_STT_EFFECT_FINISH)
        },
    }
}

fn with_transcript(
    storage: &mut BatchStorage,
    effect: VeRecognitionEffect,
    heard: viky_stt::Transcript,
) -> VeRecognitionEffect {
    match Transcript::try_from(heard) {
        Ok(transcript) => {
            let transcript = storage.transcript(transcript);
            VeRecognitionEffect {
                transcript: storage.record(transcript),
                ..effect
            }
        }
        Err(failure) => failed(storage, failure),
    }
}

fn failed(storage: &mut BatchStorage, failure: EngineFailure) -> VeRecognitionEffect {
    VeRecognitionEffect {
        completion: VE_STT_COMPLETION_FAILED,
        failure: storage.failure(failure),
        ..VeRecognitionEffect::tagged(VE_STT_EFFECT_FINISH)
    }
}

fn sampled(tag: u32, samples: &Range<usize>) -> VeRecognitionEffect {
    VeRecognitionEffect {
        sample_start: samples.start as u64,
        sample_end: samples.end as u64,
        ..VeRecognitionEffect::tagged(tag)
    }
}

fn attempted(tag: u32, attempt: AttemptId) -> VeRecognitionEffect {
    VeRecognitionEffect {
        part: attempt.part as u32,
        number: attempt.number,
        ..VeRecognitionEffect::tagged(tag)
    }
}

fn audio_format(format: AudioFormat) -> u32 {
    match format {
        AudioFormat::Wav => VE_STT_FORMAT_WAV,
        AudioFormat::AacM4a => VE_STT_FORMAT_AAC,
        AudioFormat::RawPcm16 => VE_STT_FORMAT_PCM16,
    }
}

fn credential(header: Option<CredentialHeader>) -> u32 {
    match header {
        None => VE_STT_CREDENTIAL_NONE,
        Some(CredentialHeader::AuthorizationBearer) => VE_STT_CREDENTIAL_BEARER,
        Some(CredentialHeader::XiApiKey) => VE_STT_CREDENTIAL_XI_API_KEY,
    }
}
