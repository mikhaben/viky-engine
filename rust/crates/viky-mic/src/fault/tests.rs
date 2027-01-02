use cpal::ErrorKind;
use viky_audio::{AudioFailure, DeviceId, Overflow};

use super::Fault;

fn device() -> DeviceId {
    DeviceId::new("test:microphone")
}

fn reported(kind: ErrorKind) -> Option<AudioFailure> {
    let fault = Fault::default();
    fault.report(kind);
    fault.failure(&device(), 64)
}

#[test]
fn every_fault_keeps_its_meaning_and_text() {
    assert_eq!(
        reported(ErrorKind::DeviceNotAvailable),
        Some(AudioFailure::DeviceLost { device: device() })
    );
    assert_eq!(
        reported(ErrorKind::PermissionDenied),
        Some(AudioFailure::PermissionDenied)
    );
    assert_eq!(reported(ErrorKind::RealtimeDenied), None);
    for kind in [
        ErrorKind::Xrun,
        ErrorKind::DeviceChanged,
        ErrorKind::StreamInvalidated,
    ] {
        let detail = kind.to_string();
        assert_eq!(
            reported(kind),
            Some(AudioFailure::Interrupted { detail }),
            "{kind}"
        );
    }
    for kind in [
        ErrorKind::Other,
        ErrorKind::BackendError,
        ErrorKind::DeviceBusy,
        ErrorKind::HostUnavailable,
        ErrorKind::InvalidInput,
        ErrorKind::ResourceExhausted,
        ErrorKind::UnsupportedConfig,
        ErrorKind::UnsupportedOperation,
    ] {
        let detail = kind.to_string();
        assert_eq!(
            reported(kind),
            Some(AudioFailure::Backend { detail }),
            "{kind}"
        );
    }
}

#[test]
fn the_first_fault_wins_in_either_order() {
    let overflow = Some(AudioFailure::Overflow(Overflow {
        limit: 64,
        used: 60,
        requested: 8,
    }));
    let fault = Fault::default();
    fault.overflow(60, 8);
    fault.report(ErrorKind::Xrun);
    assert_eq!(fault.failure(&device(), 64), overflow);

    let fault = Fault::default();
    fault.report(ErrorKind::Xrun);
    fault.overflow(60, 8);
    assert_eq!(fault.failure(&device(), 64), reported(ErrorKind::Xrun));
}
