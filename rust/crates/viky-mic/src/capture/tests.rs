use std::num::NonZeroUsize;
use std::sync::mpsc;
use std::thread;

use cpal::{FromSample, Sample};
use viky_audio::{AudioFailure, DeviceId, GraphEpoch, Overflow, Read};

use super::{Capture, Feed, capture};

fn size(value: usize) -> NonZeroUsize {
    NonZeroUsize::new(value).expect("a positive size")
}

fn device() -> DeviceId {
    DeviceId::new("test:microphone")
}

fn open(input_hz: u32, channels: usize, capacity_frames: usize) -> (Feed, Capture) {
    capture(
        device(),
        GraphEpoch(7),
        input_hz,
        size(channels),
        size(capacity_frames),
    )
    .expect("a supported format")
}

enum Heard {
    Packet(i64, Vec<f32>),
    Pending,
    End,
}

fn read(capture: &mut Capture) -> Result<Heard, AudioFailure> {
    Ok(match capture.read()? {
        Read::Packet(packet) => {
            assert_eq!(packet.device, "test:microphone");
            assert_eq!(packet.epoch, GraphEpoch(7));
            Heard::Packet(packet.start_sample, packet.samples.to_vec())
        }
        Read::Pending => Heard::Pending,
        Read::End => Heard::End,
    })
}

fn drain(capture: &mut Capture) -> (Vec<f32>, Result<(), AudioFailure>) {
    let mut audio = Vec::new();
    loop {
        match read(capture) {
            Ok(Heard::Packet(start, samples)) => {
                assert_eq!(start, audio.len() as i64);
                audio.extend(samples);
            }
            Ok(Heard::Pending) => thread::yield_now(),
            Ok(Heard::End) => return (audio, Ok(())),
            Err(failure) => return (audio, Err(failure)),
        }
    }
}

#[test]
fn stop_delivers_everything_recorded_before_it() {
    let (mut feed, mut capture) = open(48_000, 2, 48_000);
    let (stop, stopping) = mpsc::channel();
    let device = thread::spawn(move || {
        for _ in 0..100 {
            feed.admit(&[0.25_f32; 2 * 441], |sample| sample);
            thread::yield_now();
        }
        stop.send(()).expect("the reader waits for the device");
    });
    let mut early = Vec::new();
    while stopping.try_recv().is_err() {
        if let Heard::Packet(_, samples) = read(&mut capture).expect("recorded audio") {
            early.extend(samples);
        }
    }
    device.join().expect("the device thread");
    capture.stopped();
    while let Heard::Packet(start, samples) = read(&mut capture).expect("the last audio") {
        assert_eq!(start, early.len() as i64);
        early.extend(samples);
    }
    assert_eq!(early.len(), 44_100 / 3);
    assert!(
        early[400..14_300]
            .iter()
            .all(|sample| (sample - 0.25).abs() < 0.001)
    );
    assert!(matches!(read(&mut capture), Ok(Heard::End)));
}

#[test]
fn a_slow_reader_gets_the_accepted_audio_and_then_the_numbers() {
    let (mut feed, mut capture) = open(16_000, 2, 1_000);
    feed.admit(&[0.5_f32; 1_200], |sample| sample);
    feed.admit(&[0.5_f32; 1_200], |sample| sample);
    feed.admit(&[0.5_f32; 2], |sample| sample);
    let (audio, outcome) = drain(&mut capture);
    let overflow = Overflow {
        limit: 1_000,
        used: 600,
        requested: 600,
    };
    assert_eq!(audio, [0.5; 600]);
    assert_eq!(outcome, Err(AudioFailure::Overflow(overflow)));
    capture.stopped();
    assert!(read(&mut capture).is_err());
}

#[test]
fn a_lost_device_ends_with_its_reason_after_the_recorded_audio() {
    let (mut feed, mut capture) = open(48_000, 1, 48_000);
    feed.admit(&[0.5_f32; 480], |sample| sample);
    let lost = AudioFailure::DeviceLost { device: device() };
    feed.fault().set(lost.clone()).expect("the first failure");
    drop(feed);
    let (audio, outcome) = drain(&mut capture);
    assert_eq!(audio.len(), 160);
    assert_eq!(outcome, Err(lost));
}

#[test]
fn a_stream_that_ends_by_itself_is_a_lost_device() {
    let (feed, mut capture) = open(16_000, 1, 100);
    drop(feed);
    assert_eq!(
        drain(&mut capture).1,
        Err(AudioFailure::DeviceLost { device: device() })
    );
}

#[test]
fn cancel_discards_audio_and_failures() {
    let (mut feed, mut capture) = open(16_000, 1, 100);
    feed.admit(&[0.5_f32; 80], |sample| sample);
    feed.admit(&[0.5_f32; 80], |sample| sample);
    drop(feed);
    capture.discard();
    assert!(matches!(read(&mut capture), Ok(Heard::End)));
}

#[test]
fn quiet_reads_wait_and_stop_without_audio_is_empty() {
    let (feed, mut capture) = open(44_100, 1, 100);
    assert!(matches!(read(&mut capture), Ok(Heard::Pending)));
    drop(feed);
    capture.stopped();
    let (audio, outcome) = drain(&mut capture);
    assert!(audio.is_empty());
    assert_eq!(outcome, Ok(()));
}

#[test]
fn whole_number_formats_keep_their_centre_and_range() {
    fn heard<T: Sample>(samples: &[T]) -> Vec<f32>
    where
        f32: FromSample<T>,
    {
        let (mut feed, mut capture) = open(16_000, 1, 10);
        feed.admit(samples, f32::from_sample);
        drop(feed);
        capture.stopped();
        drain(&mut capture).0
    }
    assert_eq!(heard(&[i16::MIN, 0, 16_384]), [-1.0, 0.0, 0.5]);
    assert_eq!(heard(&[0_u16, 32_768, 49_152]), [-1.0, 0.0, 0.5]);
    assert_eq!(heard(&[i32::MIN, 0, 1 << 30]), [-1.0, 0.0, 0.5]);
}

#[test]
fn a_capacity_that_cannot_exist_is_refused() {
    let refused = capture(device(), GraphEpoch(1), 16_000, size(2), NonZeroUsize::MAX);
    assert!(matches!(
        refused.err(),
        Some(AudioFailure::UnsupportedFormat { .. })
    ));
}
