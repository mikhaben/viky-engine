use std::sync::atomic::{AtomicU8, AtomicUsize, Ordering};

use cpal::ErrorKind;
use viky_audio::{AudioFailure, DeviceId, Overflow};

use crate::device::recording;

const NO_FAULT: u8 = 0;
const OVERFLOW: u8 = 1;
const FIRST_KIND: u8 = 2;
const KINDS: [ErrorKind; 13] = [
    ErrorKind::Other,
    ErrorKind::BackendError,
    ErrorKind::DeviceBusy,
    ErrorKind::DeviceChanged,
    ErrorKind::DeviceNotAvailable,
    ErrorKind::HostUnavailable,
    ErrorKind::InvalidInput,
    ErrorKind::PermissionDenied,
    ErrorKind::ResourceExhausted,
    ErrorKind::StreamInvalidated,
    ErrorKind::UnsupportedConfig,
    ErrorKind::UnsupportedOperation,
    ErrorKind::Xrun,
];

#[derive(Debug, Default)]
pub(crate) struct Fault {
    code: AtomicU8,
    used_frames: AtomicUsize,
    requested_frames: AtomicUsize,
}

impl Fault {
    pub(crate) fn is_raised(&self) -> bool {
        self.code.load(Ordering::Relaxed) != NO_FAULT
    }

    pub(crate) fn overflow(&self, used_frames: usize, requested_frames: usize) {
        self.used_frames.store(used_frames, Ordering::Relaxed);
        self.requested_frames
            .store(requested_frames, Ordering::Relaxed);
        self.raise(OVERFLOW);
    }

    pub(crate) fn report(&self, kind: ErrorKind) {
        if kind == ErrorKind::RealtimeDenied {
            return;
        }
        let code = (FIRST_KIND..)
            .zip(KINDS)
            .find(|(_, known)| *known == kind)
            .map_or(FIRST_KIND, |(code, _)| code);
        self.raise(code);
    }

    fn raise(&self, code: u8) {
        let _ = self
            .code
            .compare_exchange(NO_FAULT, code, Ordering::Release, Ordering::Relaxed);
    }

    pub(crate) fn failure(&self, device: &DeviceId, limit_frames: usize) -> Option<AudioFailure> {
        match self.code.load(Ordering::Acquire) {
            NO_FAULT => None,
            OVERFLOW => Some(AudioFailure::Overflow(Overflow {
                limit: limit_frames,
                used: self.used_frames.load(Ordering::Relaxed),
                requested: self.requested_frames.load(Ordering::Relaxed),
            })),
            code => Some(recording(KINDS[usize::from(code - FIRST_KIND)], device)),
        }
    }
}

#[cfg(test)]
mod tests;
