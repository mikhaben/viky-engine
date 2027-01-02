use cpal::{ErrorKind, SampleFormat, SupportedBufferSize, SupportedStreamConfigRange};
use viky_audio::{AudioFailure, DeviceId};

use super::{closest, opening};

fn range(channels: u16, low: u32, high: u32, format: SampleFormat) -> SupportedStreamConfigRange {
    SupportedStreamConfigRange::new(channels, low, high, SupportedBufferSize::Unknown, format)
}

#[test]
fn the_format_nearest_to_speech_is_chosen() {
    let chosen = closest(
        [
            range(1, 8_000, 96_000, SampleFormat::I24),
            range(2, 8_000, 96_000, SampleFormat::F32),
            range(1, 44_100, 48_000, SampleFormat::F32),
            range(1, 8_000, 96_000, SampleFormat::I16),
        ]
        .into_iter(),
    )
    .expect("a usable format");
    assert_eq!(
        (
            chosen.channels(),
            chosen.sample_rate(),
            chosen.sample_format()
        ),
        (1, 16_000, SampleFormat::I16)
    );
    let only_fast = closest([range(2, 44_100, 48_000, SampleFormat::U16)].into_iter());
    assert_eq!(only_fast.map(|format| format.sample_rate()), Some(44_100));
    assert!(closest([range(1, 8_000, 48_000, SampleFormat::I24)].into_iter()).is_none());
}

#[test]
fn a_refused_start_names_its_cause() {
    let device = DeviceId::new("test:microphone");
    assert_eq!(
        opening(&ErrorKind::DeviceNotAvailable.into(), Some(&device)),
        AudioFailure::DeviceMissing {
            device: Some(device.clone())
        }
    );
    let refused = opening(&ErrorKind::PermissionDenied.into(), Some(&device));
    assert_eq!(refused.code(), "input-permission-denied");
}
