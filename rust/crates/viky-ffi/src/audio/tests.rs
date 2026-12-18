use std::ptr;
use std::slice;

use super::handles::Unusable;
use super::*;
use crate::abi::{VE_STATUS_POISONED, VE_STATUS_STALE_HANDLE, VeSamples};

const START_NS: u64 = 1_000_000_000;
const MILLISECOND: u64 = 1_000_000;
const MICROPHONE: &str = "built-in";
const HEADSET: &str = "headset";

struct Answer {
    status: i32,
    refusal: u32,
    code: String,
    message: String,
    segments: Vec<VeAudioSegment>,
    events: Vec<(u32, i64, u32, i64, Vec<f32>)>,
}

fn answered(call: impl FnOnce(*mut VeAudioReply) -> i32) -> Answer {
    let mut reply = VeAudioReply::EMPTY;
    let status = call(&raw mut reply);
    let answer = Answer {
        status,
        refusal: reply.refusal,
        code: string(reply.refusal_code),
        message: string(reply.refusal_message),
        segments: copied(reply.segments, reply.segment_count),
        events: copied(reply.events, reply.event_count)
            .into_iter()
            .map(|event| {
                let samples = copied(event.samples.data, event.samples.count);
                let start = event.samples_start;
                (event.tag, event.at_sample, event.end_cause, start, samples)
            })
            .collect(),
    };
    unsafe {
        ve_audio_reply_release(&raw mut reply);
        ve_audio_reply_release(&raw mut reply);
    }
    assert!(reply.storage.is_null());
    answer
}

fn copied<T: Copy>(data: *const T, count: u64) -> Vec<T> {
    if count == 0 {
        return Vec::new();
    }
    unsafe { slice::from_raw_parts(data, usize::try_from(count).unwrap()) }.to_vec()
}

fn string(text: VeText) -> String {
    String::from_utf8(copied(text.data, text.count)).unwrap()
}

fn text(value: &str) -> VeText {
    VeText {
        data: value.as_ptr(),
        count: value.len() as u64,
        present: 1,
        reserved: 0,
    }
}

fn create_arbiter() -> u64 {
    let mut arbiter = 0;
    assert_eq!(unsafe { ve_arbiter_create(&raw mut arbiter) }, VE_STATUS_OK);
    arbiter
}

fn acquire(arbiter: u64, device: &str, owner: u64) -> (u64, Answer) {
    let mut lease = u64::MAX;
    let answer = answered(|reply| unsafe {
        ve_audio_acquire(arbiter, text(device), owner, &raw mut lease, reply)
    });
    (lease, answer)
}

fn packet(device: &str, samples: &[f32], epoch: u64, start_sample: i64) -> VeAudioPacket {
    VeAudioPacket {
        device: text(device),
        samples: VeSamples {
            data: samples.as_ptr(),
            count: samples.len() as u64,
        },
        graph_epoch: epoch,
        start_sample,
        captured_at_nanoseconds: START_NS + start_sample as u64 * 62_500,
        has_capture_time: 1,
        reserved: 0,
    }
}

fn admit(arbiter: u64, lease: u64, activator: u64, packet: &VeAudioPacket) -> Answer {
    answered(|reply| unsafe { ve_audio_admit(arbiter, lease, activator, packet, reply) })
}

#[test]
fn only_the_lease_holder_gets_audio_and_only_outside_the_pause() {
    let arbiter = create_arbiter();
    let (lease, acquired) = acquire(arbiter, MICROPHONE, 1);
    assert_eq!(acquired.status, VE_STATUS_OK);
    let (refused, busy) = acquire(arbiter, MICROPHONE, 2);
    assert_eq!((refused, busy.status), (0, VE_AUDIO_STATUS_REFUSED));
    assert_eq!(busy.code, "input-busy");
    assert_eq!(busy.message, "input built-in is held by owner 1");
    assert_eq!(ve_arbiter_close(arbiter), VE_AUDIO_STATUS_LEASED);

    for (at_ms, paused) in [(20, 1), (40, 0)] {
        let at = START_NS + at_ms * MILLISECOND;
        let edge = answered(|reply| unsafe { ve_audio_pause(arbiter, lease, at, paused, reply) });
        assert_eq!(edge.status, VE_STATUS_OK);
    }
    let samples = vec![0.5; 1_600];
    let admitted = admit(arbiter, lease, 0, &packet(MICROPHONE, &samples, 1, 0));
    assert_eq!(
        admitted.segments,
        [
            VeAudioSegment {
                offset: 0,
                count: 320,
                start_sample: 0,
                lost_samples: 0,
            },
            VeAudioSegment {
                offset: 640,
                count: 960,
                start_sample: 640,
                lost_samples: 0,
            },
        ]
    );

    let moved = admit(arbiter, lease, 0, &packet(HEADSET, &samples, 2, 1_600));
    assert_eq!(moved.refusal, VE_AUDIO_REFUSAL_WRONG_DEVICE);
    let mut rebound = 0;
    let rebind = answered(|reply| unsafe {
        ve_audio_rebind(arbiter, lease, 0, text(HEADSET), &raw mut rebound, reply)
    });
    assert_eq!(rebind.status, VE_STATUS_OK);
    let late = admit(arbiter, rebound, 0, &packet(MICROPHONE, &samples, 1, 1_600));
    assert_eq!(late.refusal, VE_AUDIO_REFUSAL_STALE_GRAPH);
    let resumed = admit(arbiter, rebound, 0, &packet(HEADSET, &samples, 2, 3_200));
    assert_eq!(resumed.segments[0].lost_samples, 1_600);

    assert_eq!(ve_audio_revoke(arbiter, rebound), VE_STATUS_OK);
    let revoked = admit(arbiter, rebound, 0, &packet(HEADSET, &samples, 2, 4_800));
    assert_eq!(revoked.refusal, VE_AUDIO_REFUSAL_STALE_LEASE);
    assert!(revoked.segments.is_empty());
    assert_eq!(ve_audio_release(arbiter, rebound), VE_STATUS_OK);
    assert_eq!(ve_audio_release(arbiter, rebound), VE_STATUS_OK);
    assert_eq!(ve_arbiter_close(arbiter), VE_STATUS_OK);
    assert_eq!(ve_arbiter_close(arbiter), VE_STATUS_STALE_HANDLE);
    assert_eq!(
        acquire(arbiter, HEADSET, 3).1.status,
        VE_STATUS_STALE_HANDLE
    );
}

#[test]
fn malformed_packets_are_refused_without_moving_the_lease() {
    let arbiter = create_arbiter();
    let (lease, _) = acquire(arbiter, MICROPHONE, 1);
    let samples = [0.5; 160];
    let valid = packet(MICROPHONE, &samples, 1, 0);
    let invalid_utf8 = [0xFF_u8];
    for malformed in [
        VeAudioPacket {
            samples: VeSamples {
                data: ptr::null(),
                count: 1,
            },
            ..valid
        },
        VeAudioPacket {
            samples: VeSamples {
                data: samples.as_ptr(),
                count: u64::MAX,
            },
            ..valid
        },
        VeAudioPacket {
            device: VeText {
                data: invalid_utf8.as_ptr(),
                count: 1,
                present: 1,
                reserved: 0,
            },
            ..valid
        },
        VeAudioPacket {
            has_capture_time: 2,
            ..valid
        },
    ] {
        let answer = admit(arbiter, lease, 0, &malformed);
        assert_eq!(answer.status, VE_STATUS_INVALID_INPUT);
    }
    unsafe {
        assert_eq!(
            ve_audio_admit(arbiter, lease, 0, &raw const valid, ptr::null_mut()),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(ve_arbiter_create(ptr::null_mut()), VE_STATUS_INVALID_INPUT);
    }
    assert_eq!(admit(arbiter, lease, 0, &valid).segments[0].count, 160);
    ve_audio_release(arbiter, lease);
    assert_eq!(ve_arbiter_close(arbiter), VE_STATUS_OK);
}

#[test]
fn a_panic_poisons_one_handle_which_can_still_be_closed() {
    let handles = Handles::new();
    let poisoned = handles.insert(1);
    let healthy = handles.insert(2);
    let outcome = handles.with(poisoned, |_: &mut i32| -> i32 { panic!("synthetic panic") });
    assert_eq!(outcome, Err(Unusable::Poisoned));
    assert_eq!(
        handles.with(poisoned, |value| *value),
        Err(Unusable::Poisoned)
    );
    assert_eq!(handles.with(healthy, |value| *value), Ok(2));
    assert_eq!(handles.remove_when(poisoned, |_| false), Ok(()));
    assert_eq!(handles.remove(poisoned), Err(Unusable::Stale));
    assert_eq!(
        Refusal::from(Unusable::Poisoned).status(),
        VE_STATUS_POISONED
    );
}

#[test]
fn reservations_report_the_full_budget_and_outlive_its_handle() {
    let (mut process, mut take, mut reservation, mut used) = (0, 0, 0, 0);
    unsafe {
        assert_eq!(
            ve_audio_budget_create(0, 250, &raw mut process),
            VE_STATUS_OK
        );
        assert_eq!(
            ve_audio_budget_create(process, 200, &raw mut take),
            VE_STATUS_OK
        );
        assert_eq!(
            ve_audio_budget_create(0, 0, &raw mut used),
            VE_STATUS_INVALID_INPUT
        );
    }
    let held =
        answered(|reply| unsafe { ve_audio_reserve(take, 150, &raw mut reservation, reply) });
    assert_eq!(held.status, VE_STATUS_OK);
    let mut refused = u64::MAX;
    let overflow =
        answered(|reply| unsafe { ve_audio_reserve(process, 101, &raw mut refused, reply) });
    assert_eq!((refused, overflow.status), (0, VE_AUDIO_STATUS_REFUSED));
    assert_eq!(overflow.code, "input-audio-overflow");
    assert_eq!(
        overflow.message,
        "max_buffered_samples=250, buffered_samples=150, asked_samples=101"
    );

    assert_eq!(ve_audio_budget_close(take), VE_STATUS_OK);
    unsafe { ve_audio_budget_used(process, &raw mut used) };
    assert_eq!(used, 150);
    assert_eq!(ve_audio_unreserve(reservation), VE_STATUS_OK);
    assert_eq!(ve_audio_unreserve(reservation), VE_STATUS_STALE_HANDLE);
    unsafe { ve_audio_budget_used(process, &raw mut used) };
    assert_eq!(used, 0);
    assert_eq!(ve_audio_budget_close(process), VE_STATUS_OK);
}

#[test]
fn activation_edges_and_their_audio_cross_the_boundary_once() {
    let arbiter = create_arbiter();
    let (lease, _) = acquire(arbiter, MICROPHONE, 1);
    let (mut budget, mut activator) = (0, 0);
    let policy = VeAudioActivation {
        speech_threshold_dbfs: -40.0,
        window_samples: 100,
        attack_samples: 200,
        hangover_samples: 300,
        pre_roll_samples: 1_000,
    };
    unsafe { ve_audio_budget_create(0, 1_000, &raw mut budget) };
    let created = answered(|reply| unsafe {
        ve_audio_activator_create(budget, &raw const policy, &raw mut activator, reply)
    });
    assert_eq!(created.status, VE_STATUS_OK);
    let armed =
        answered(|reply| unsafe { ve_audio_activator_arm(activator, lease, START_NS, reply) });
    assert_eq!(armed.status, VE_STATUS_OK);

    let speech = [0.5; 300];
    let heard = admit(
        arbiter,
        lease,
        activator,
        &packet(MICROPHONE, &speech, 1, 0),
    );
    let edges: Vec<_> = heard
        .events
        .into_iter()
        .filter(|event| event.0 != VE_AUDIO_EVENT_LEVEL)
        .collect();
    assert_eq!(
        edges,
        [
            (VE_AUDIO_EVENT_STARTED, 200, 0, 0, vec![0.5; 200]),
            (VE_AUDIO_EVENT_AUDIO, 200, 0, 200, vec![0.5; 100]),
        ]
    );

    let stop = |cause| answered(|reply| unsafe { ve_audio_activator_end(activator, cause, reply) });
    let ended = (
        VE_AUDIO_EVENT_ENDED,
        300,
        VE_AUDIO_END_STOPPED,
        0,
        Vec::new(),
    );
    assert_eq!(stop(VE_AUDIO_END_STOPPED).events, [ended]);
    assert!(stop(VE_AUDIO_END_STOPPED).events.is_empty());
    assert_eq!(stop(VE_AUDIO_END_SILENCE).status, VE_STATUS_INVALID_INPUT);
    assert_eq!(ve_audio_activator_drained(activator), VE_STATUS_OK);
    assert_eq!(ve_audio_activator_close(activator), VE_STATUS_OK);
    assert_eq!(ve_audio_budget_close(budget), VE_STATUS_OK);
    ve_audio_release(arbiter, lease);
    assert_eq!(ve_arbiter_close(arbiter), VE_STATUS_OK);
}
