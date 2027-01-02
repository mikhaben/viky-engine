use std::num::NonZeroUsize;
use std::sync::Barrier;
use std::{hint, thread};

use allocation_counter::measure;
use cpal::{
    ErrorKind, FromSample, InputCallbackInfo, InputStreamTimestamp, SizedSample, StreamInstant,
};
use viky_audio::{AudioFailure, DeviceId, GraphEpoch, Overflow, Read};

use super::callbacks;
use crate::capture::{Capture, Feed, capture};

const CAPACITY: usize = 64;

fn open() -> (Feed, Capture) {
    capture(
        DeviceId::new("test:microphone"),
        GraphEpoch(1),
        16_000,
        NonZeroUsize::MIN,
        NonZeroUsize::new(CAPACITY).expect("a positive size"),
    )
    .expect("a supported format")
}

fn now() -> InputCallbackInfo {
    InputCallbackInfo::new(InputStreamTimestamp {
        callback: StreamInstant::ZERO,
        capture: StreamInstant::ZERO,
    })
}

fn first_failure(capture: &mut Capture) -> AudioFailure {
    loop {
        match capture.read() {
            Ok(Read::Packet(_) | Read::Pending) => {}
            Ok(Read::End) => panic!("a fault never ends a take in silence"),
            Err(failure) => return failure,
        }
    }
}

fn allocations_of_a_take<T>(silence: T, kind: Option<ErrorKind>) -> u64
where
    T: SizedSample,
    f32: FromSample<T>,
{
    let (feed, mut capture) = open();
    let (mut heard, mut failed) = callbacks::<T>(feed);
    let (samples, info) = ([silence; 48], now());
    let counted = measure(|| {
        heard(&samples, &info);
        if let Some(kind) = kind {
            failed(kind.into());
        }
        heard(&samples, &info);
        heard(&samples, &info);
    });
    assert_eq!(counted.count_current, 0);
    first_failure(&mut capture);
    counted.count_total
}

#[test]
fn neither_callback_allocates_while_recording_overflowing_or_failing() {
    for kind in [
        None,
        Some(ErrorKind::Xrun),
        Some(ErrorKind::DeviceNotAvailable),
        Some(ErrorKind::BackendError),
    ] {
        assert_eq!(allocations_of_a_take(0.0_f32, kind), 0, "f32 {kind:?}");
        assert_eq!(allocations_of_a_take(0_i16, kind), 0, "i16 {kind:?}");
        assert_eq!(allocations_of_a_take(32_768_u16, kind), 0, "u16 {kind:?}");
        assert_eq!(allocations_of_a_take(0_i32, kind), 0, "i32 {kind:?}");
    }
}

#[test]
fn simultaneous_first_faults_leave_one_whole_answer() {
    const ROUNDS: usize = 10_000;
    let overflow = AudioFailure::Overflow(Overflow {
        limit: CAPACITY,
        used: CAPACITY,
        requested: 8,
    });
    let overload = AudioFailure::Interrupted {
        detail: ErrorKind::Xrun.to_string(),
    };
    for _ in 0..ROUNDS {
        let (feed, mut capture) = open();
        let (mut heard, mut failed) = callbacks::<f32>(feed);
        heard(&[0.5; CAPACITY], &now());
        let together = Barrier::new(2);
        let seen = thread::scope(|scope| {
            scope.spawn(|| {
                together.wait();
                heard(&[0.5; 8], &now());
            });
            scope.spawn(|| {
                together.wait();
                failed(ErrorKind::Xrun.into());
            });
            loop {
                if let Some(failure) = capture.fault() {
                    break failure;
                }
                hint::spin_loop();
            }
        });
        assert!(seen == overflow || seen == overload, "{seen:?}");
        assert_eq!(first_failure(&mut capture), seen);
        assert_eq!(first_failure(&mut capture), seen);
    }
}
