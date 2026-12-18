use std::ptr;

use viky_audio::{ActivationEvent, Admitted, AudioFailure, Clip, EndCause};

use super::abi::*;
use super::handles::Unusable;
use crate::abi::{
    VE_STATUS_INVALID_INPUT, VE_STATUS_OK, VE_STATUS_POISONED, VE_STATUS_STALE_HANDLE, VeSamples,
};
use crate::decode::InvalidInput;
use crate::encode::BatchStorage;

pub(super) enum Refusal {
    InvalidInput,
    Unusable(Unusable),
    Audio(AudioFailure),
}

impl From<InvalidInput> for Refusal {
    fn from(_: InvalidInput) -> Self {
        Self::InvalidInput
    }
}

impl From<Unusable> for Refusal {
    fn from(unusable: Unusable) -> Self {
        Self::Unusable(unusable)
    }
}

impl From<AudioFailure> for Refusal {
    fn from(failure: AudioFailure) -> Self {
        Self::Audio(failure)
    }
}

impl Refusal {
    pub(super) fn status(&self) -> i32 {
        match self {
            Self::InvalidInput => VE_STATUS_INVALID_INPUT,
            Self::Unusable(Unusable::Stale) => VE_STATUS_STALE_HANDLE,
            Self::Unusable(Unusable::Poisoned) => VE_STATUS_POISONED,
            Self::Unusable(Unusable::InUse) => VE_AUDIO_STATUS_LEASED,
            Self::Audio(_) => VE_AUDIO_STATUS_REFUSED,
        }
    }
}

pub(super) fn status(outcome: Result<(), Refusal>) -> i32 {
    outcome.map_or_else(|refusal| refusal.status(), |()| VE_STATUS_OK)
}

#[derive(Default)]
pub(super) struct Reply {
    storage: BatchStorage,
    segments: Vec<VeAudioSegment>,
    events: Vec<VeAudioEvent>,
}

impl Reply {
    pub(super) fn admitted(admitted: &Admitted<'_>) -> Self {
        let segments = admitted
            .segments()
            .iter()
            .map(|segment| VeAudioSegment {
                offset: segment.range.start as u64,
                count: segment.range.len() as u64,
                start_sample: segment.start_sample,
                lost_samples: segment.gap.map_or(0, |gap| gap.lost_samples),
            })
            .collect();
        Self {
            segments,
            ..Self::default()
        }
    }

    pub(super) fn add_events(&mut self, events: impl IntoIterator<Item = ActivationEvent>) {
        for event in events {
            let record = self.event(event);
            self.events.push(record);
        }
    }

    pub(super) fn into_raw(mut self) -> VeAudioReply {
        let mut raw = VeAudioReply {
            segment_count: self.segments.len() as u64,
            event_count: self.events.len() as u64,
            ..VeAudioReply::EMPTY
        };
        if !self.segments.is_empty() {
            raw.segments = self.storage.keep(self.segments);
        }
        if !self.events.is_empty() {
            raw.events = self.storage.keep(self.events);
        }
        if raw.segment_count + raw.event_count > 0 {
            raw.storage = Box::into_raw(Box::new(self.storage)).cast();
        }
        raw
    }

    pub(super) fn refused(refusal: &Refusal) -> VeAudioReply {
        let Refusal::Audio(failure) = refusal else {
            return VeAudioReply::EMPTY;
        };
        let mut storage = BatchStorage::default();
        VeAudioReply {
            refusal: match failure {
                AudioFailure::StaleLease => VE_AUDIO_REFUSAL_STALE_LEASE,
                AudioFailure::WrongDevice { .. } => VE_AUDIO_REFUSAL_WRONG_DEVICE,
                AudioFailure::StaleGraph { .. } => VE_AUDIO_REFUSAL_STALE_GRAPH,
                _ => VE_AUDIO_REFUSAL_OTHER,
            },
            refusal_code: storage.text(failure.code().to_owned()),
            refusal_message: storage.text(failure.to_string()),
            storage: Box::into_raw(Box::new(storage)).cast(),
            ..VeAudioReply::EMPTY
        }
    }

    pub(super) unsafe fn release(raw: VeAudioReply) {
        if !raw.storage.is_null() {
            drop(unsafe { Box::from_raw(raw.storage.cast::<BatchStorage>()) });
        }
    }

    fn event(&mut self, event: ActivationEvent) -> VeAudioEvent {
        match event {
            ActivationEvent::Level { at_sample, dbfs } => VeAudioEvent {
                at_sample,
                dbfs,
                ..VeAudioEvent::tagged(VE_AUDIO_EVENT_LEVEL)
            },
            ActivationEvent::Started {
                at_sample,
                pre_roll,
            } => {
                let (samples, samples_start) = self.clip(pre_roll);
                VeAudioEvent {
                    at_sample,
                    samples,
                    samples_start,
                    ..VeAudioEvent::tagged(VE_AUDIO_EVENT_STARTED)
                }
            }
            ActivationEvent::Audio(clip) => {
                let (samples, samples_start) = self.clip(Some(clip));
                VeAudioEvent {
                    at_sample: samples_start,
                    samples,
                    samples_start,
                    ..VeAudioEvent::tagged(VE_AUDIO_EVENT_AUDIO)
                }
            }
            ActivationEvent::Ended { at_sample, cause } => VeAudioEvent {
                at_sample,
                end_cause: match cause {
                    EndCause::Silence => VE_AUDIO_END_SILENCE,
                    EndCause::Stopped => VE_AUDIO_END_STOPPED,
                    EndCause::Disarmed => VE_AUDIO_END_DISARMED,
                },
                ..VeAudioEvent::tagged(VE_AUDIO_EVENT_ENDED)
            },
        }
    }

    fn clip(&mut self, clip: Option<Clip>) -> (VeSamples, i64) {
        match clip {
            Some(clip) if !clip.samples.is_empty() => {
                let count = clip.samples.len() as u64;
                let data = self.storage.keep(clip.samples);
                (VeSamples { data, count }, clip.start_sample)
            }
            _ => (
                VeSamples {
                    data: ptr::null(),
                    count: 0,
                },
                0,
            ),
        }
    }
}
