use viky_audio::{
    Admitted, Arbiter, AudioFailure, Busy, DeviceId, Gap, GraphEpoch, Lease, NANOS_PER_SAMPLE,
    OwnerId, Packet,
};

const MICROPHONE: &str = "built-in";
const HEADSET: &str = "headset";
const MILLISECOND: u64 = 1_000_000;
const START: u64 = 1_000 * MILLISECOND;

fn ramp(count: usize) -> Vec<f32> {
    (0..count).map(|index| index as f32).collect()
}

fn packet(samples: &[f32], start_sample: i64, captured_at_ns: Option<u64>) -> Packet<'_> {
    Packet {
        device: MICROPHONE,
        epoch: GraphEpoch(1),
        start_sample,
        captured_at_ns,
        samples,
    }
}

#[expect(
    clippy::unwrap_used,
    reason = "frozen when this crate joined the workspace lints"
)]
fn acquired() -> (Arbiter, Lease) {
    let mut arbiter = Arbiter::new();
    let lease = arbiter
        .acquire(DeviceId::new(MICROPHONE), OwnerId(1))
        .unwrap();
    (arbiter, lease)
}

fn spans(admitted: &Admitted<'_>) -> Vec<(usize, usize)> {
    admitted
        .segments()
        .iter()
        .map(|segment| (segment.range.start, segment.range.end))
        .collect()
}

fn paused_gap() -> Option<Gap> {
    Some(Gap {
        paused: true,
        ..Gap::default()
    })
}

#[test]
fn a_second_owner_waits_for_the_first_graph_to_close() {
    let (mut arbiter, first) = acquired();
    let busy = Busy {
        device: DeviceId::new(MICROPHONE),
        owner: OwnerId(1),
    };
    assert_eq!(
        arbiter.acquire(DeviceId::new(MICROPHONE), OwnerId(2)),
        Err(busy.clone())
    );
    arbiter.revoke(first);
    assert_eq!(
        arbiter.acquire(DeviceId::new(MICROPHONE), OwnerId(2)),
        Err(busy)
    );
    assert!(arbiter.acquire(DeviceId::new(HEADSET), OwnerId(2)).is_ok());

    arbiter.release(first);
    assert!(
        arbiter
            .acquire(DeviceId::new(MICROPHONE), OwnerId(2))
            .is_ok()
    );
}

#[test]
fn a_late_edge_from_the_first_owner_cannot_touch_the_second() {
    let (mut arbiter, first) = acquired();
    arbiter.release(first);
    let second = arbiter
        .acquire(DeviceId::new(MICROPHONE), OwnerId(2))
        .unwrap();

    arbiter.release(first);
    arbiter.revoke(first);
    assert_eq!(
        arbiter.pause(first, START, true),
        Err(AudioFailure::StaleLease)
    );
    assert_eq!(
        arbiter.retire_graph(first, GraphEpoch(1)),
        Err(AudioFailure::StaleLease)
    );
    assert_eq!(
        arbiter.rebind(first, DeviceId::new(HEADSET)),
        Err(AudioFailure::StaleLease)
    );

    let samples = ramp(160);
    let audio = packet(&samples, 0, Some(START));
    assert_eq!(arbiter.admit(first, &audio), Err(AudioFailure::StaleLease));
    assert_eq!(spans(&arbiter.admit(second, &audio).unwrap()), [(0, 160)]);
    assert_eq!(arbiter.is_paused(second), Ok(false));
    assert_eq!(arbiter.live_leases(), 1);
}

#[test]
fn a_revoked_lease_admits_nothing_while_its_graph_closes() {
    let (mut arbiter, lease) = acquired();
    arbiter.revoke(lease);
    let samples = ramp(160);
    assert_eq!(
        arbiter.admit(lease, &packet(&samples, 0, Some(START))),
        Err(AudioFailure::StaleLease)
    );
    assert_eq!(arbiter.live_leases(), 1);
    arbiter.release(lease);
    arbiter.release(lease);
    assert_eq!(arbiter.live_leases(), 0);
}

#[test]
fn audio_from_another_device_needs_an_explicit_rebind_that_keeps_the_pause() {
    let (mut arbiter, lease) = acquired();
    let samples = ramp(160);
    let switched = Packet {
        device: HEADSET,
        epoch: GraphEpoch(2),
        ..packet(&samples, 0, Some(START))
    };
    assert_eq!(
        arbiter.admit(lease, &switched),
        Err(AudioFailure::WrongDevice {
            leased: DeviceId::new(MICROPHONE),
            packet: DeviceId::new(HEADSET),
        })
    );

    arbiter.pause(lease, START, true).unwrap();
    let moved = arbiter.rebind(lease, DeviceId::new(HEADSET)).unwrap();
    assert_eq!(
        arbiter.admit(lease, &switched),
        Err(AudioFailure::StaleLease)
    );
    assert_eq!(arbiter.is_paused(moved), Ok(true));
    assert!(
        arbiter
            .admit(moved, &switched)
            .unwrap()
            .segments()
            .is_empty()
    );
    assert!(
        arbiter
            .acquire(DeviceId::new(MICROPHONE), OwnerId(2))
            .is_ok()
    );
}

#[test]
fn a_late_packet_from_the_previous_device_is_stale_after_a_rebind() {
    let (mut arbiter, lease) = acquired();
    let samples = ramp(160);
    let previous = packet(&samples, 0, Some(START));
    arbiter.admit(lease, &previous).unwrap();
    let moved = arbiter.rebind(lease, DeviceId::new(HEADSET)).unwrap();

    let late = Packet {
        start_sample: 160,
        ..previous
    };
    assert_eq!(
        arbiter.admit(moved, &late),
        Err(AudioFailure::StaleGraph {
            packet: GraphEpoch(1),
            oldest_admissible: GraphEpoch(2),
        })
    );
    let current = Packet {
        device: HEADSET,
        epoch: GraphEpoch(2),
        ..late
    };
    assert_eq!(spans(&arbiter.admit(moved, &current).unwrap()), [(0, 160)]);
}

#[test]
fn a_rebind_cannot_take_a_device_another_owner_holds() {
    let (mut arbiter, lease) = acquired();
    arbiter.acquire(DeviceId::new(HEADSET), OwnerId(2)).unwrap();
    assert_eq!(
        arbiter.rebind(lease, DeviceId::new(HEADSET)),
        Err(AudioFailure::Busy(Busy {
            device: DeviceId::new(HEADSET),
            owner: OwnerId(2),
        }))
    );
    let samples = ramp(160);
    assert!(
        arbiter
            .admit(lease, &packet(&samples, 0, Some(START)))
            .is_ok()
    );
}

#[test]
fn audio_queued_by_a_retired_graph_is_refused_before_the_next_graph_speaks() {
    let (mut arbiter, lease) = acquired();
    let samples = ramp(160);
    arbiter
        .admit(lease, &packet(&samples, 0, Some(START)))
        .unwrap();
    arbiter.retire_graph(lease, GraphEpoch(1)).unwrap();
    assert_eq!(
        arbiter.admit(
            lease,
            &packet(&samples, 160, Some(START + 10 * MILLISECOND))
        ),
        Err(AudioFailure::StaleGraph {
            packet: GraphEpoch(1),
            oldest_admissible: GraphEpoch(2),
        })
    );

    let rebuilt = Packet {
        epoch: GraphEpoch(2),
        ..packet(&samples, 320, Some(START + 500 * MILLISECOND))
    };
    let admitted = arbiter.admit(lease, &rebuilt).unwrap();
    assert_eq!(
        admitted.segments()[0].gap,
        Some(Gap {
            paused: false,
            graph_changed: true,
            lost_samples: 160,
        })
    );
}

#[test]
fn repeated_audio_is_refused_and_missing_audio_is_counted() {
    let (mut arbiter, lease) = acquired();
    let samples = ramp(160);
    arbiter
        .admit(lease, &packet(&samples, 0, Some(START)))
        .unwrap();
    assert_eq!(
        arbiter.admit(lease, &packet(&samples, 159, Some(START))),
        Err(AudioFailure::RepeatedPosition {
            packet: 159,
            expected: 160,
        })
    );
    let after_loss = arbiter
        .admit(
            lease,
            &packet(&samples, 1_000, Some(START + 100 * MILLISECOND)),
        )
        .unwrap();
    assert_eq!(
        after_loss.segments()[0].gap,
        Some(Gap {
            lost_samples: 840,
            ..Gap::default()
        })
    );
    let contiguous = arbiter
        .admit(
            lease,
            &packet(&samples, 1_160, Some(START + 110 * MILLISECOND)),
        )
        .unwrap();
    assert_eq!(contiguous.segments()[0].gap, None);
}

#[test]
fn one_buffer_spanning_two_pauses_keeps_exactly_the_audio_between_them() {
    let (mut arbiter, lease) = acquired();
    for (at_ms, paused) in [(20, true), (40, false), (60, true), (80, false)] {
        arbiter
            .pause(lease, START + at_ms * MILLISECOND, paused)
            .unwrap();
    }
    let samples = ramp(1_600);
    let admitted = arbiter
        .admit(lease, &packet(&samples, 100, Some(START)))
        .unwrap();

    assert_eq!(spans(&admitted), [(0, 320), (640, 960), (1_280, 1_600)]);
    let starts: Vec<i64> = admitted
        .segments()
        .iter()
        .map(|segment| segment.start_sample)
        .collect();
    assert_eq!(starts, [100, 740, 1_380]);
    let gaps: Vec<Option<Gap>> = admitted
        .segments()
        .iter()
        .map(|segment| segment.gap)
        .collect();
    assert_eq!(gaps, [None, paused_gap(), paused_gap()]);
    assert_eq!(
        admitted.segments()[1].captured_at_ns,
        Some(START + 40 * MILLISECOND)
    );
    let heard: Vec<f32> = admitted
        .audio()
        .flat_map(|(_, audio)| audio.iter().copied())
        .collect();
    let expected: Vec<f32> = (0..320)
        .chain(640..960)
        .chain(1_280..1_600)
        .map(|index| index as f32)
        .collect();
    assert_eq!(heard, expected);
}

#[test]
fn a_sample_that_straddles_a_pause_edge_is_excluded() {
    let (mut arbiter, lease) = acquired();
    let half = NANOS_PER_SAMPLE / 2;
    arbiter
        .pause(lease, START + 10 * NANOS_PER_SAMPLE + half, true)
        .unwrap();
    arbiter
        .pause(lease, START + 20 * NANOS_PER_SAMPLE + half, false)
        .unwrap();
    let samples = ramp(100);
    let admitted = arbiter
        .admit(lease, &packet(&samples, 0, Some(START)))
        .unwrap();
    assert_eq!(spans(&admitted), [(0, 10), (21, 100)]);
}

#[test]
fn buffers_are_judged_by_capture_time_however_late_they_arrive() {
    let (mut arbiter, lease) = acquired();
    arbiter
        .pause(lease, START + 100 * MILLISECOND, true)
        .unwrap();
    arbiter
        .pause(lease, START + 250 * MILLISECOND, false)
        .unwrap();
    let samples = ramp(1_600);
    let mut heard = Vec::new();
    for index in 0..4_u64 {
        let captured = START + index * 100 * MILLISECOND;
        let admitted = arbiter
            .admit(
                lease,
                &packet(&samples, index as i64 * 1_600, Some(captured)),
            )
            .unwrap();
        heard.push(spans(&admitted));
    }
    let expected: [&[(usize, usize)]; 4] = [&[(0, 1_600)], &[], &[(800, 1_600)], &[(0, 1_600)]];
    assert_eq!(heard, expected);
}

#[test]
fn a_pause_that_fell_between_buffers_is_still_reported() {
    let (mut arbiter, lease) = acquired();
    let samples = ramp(1_600);
    arbiter
        .admit(lease, &packet(&samples, 0, Some(START)))
        .unwrap();
    arbiter
        .pause(lease, START + 300 * MILLISECOND, true)
        .unwrap();
    arbiter
        .pause(lease, START + 600 * MILLISECOND, false)
        .unwrap();
    let resumed = arbiter
        .admit(
            lease,
            &packet(&samples, 1_600, Some(START + 900 * MILLISECOND)),
        )
        .unwrap();
    assert_eq!(spans(&resumed), [(0, 1_600)]);
    assert_eq!(resumed.segments()[0].gap, paused_gap());
}

#[test]
fn audio_without_a_capture_time_is_refused_once_a_pause_could_cover_it() {
    let (mut arbiter, lease) = acquired();
    let samples = ramp(160);
    let mut next = 0;
    let mut admits = |arbiter: &mut Arbiter, captured_at_ns: Option<u64>| {
        let admitted = arbiter
            .admit(lease, &packet(&samples, next, captured_at_ns))
            .unwrap();
        next += 160;
        spans(&admitted) == [(0, 160)]
    };

    assert!(admits(&mut arbiter, None));
    arbiter.pause(lease, START, true).unwrap();
    assert!(!admits(&mut arbiter, None));
    arbiter
        .pause(lease, START + 500 * MILLISECOND, false)
        .unwrap();
    assert!(!admits(&mut arbiter, None));
    assert!(admits(&mut arbiter, Some(START + 600 * MILLISECOND)));
    assert!(admits(&mut arbiter, None));
}

#[test]
fn a_settled_pause_still_covers_a_buffer_that_claims_an_earlier_time() {
    let (mut arbiter, lease) = acquired();
    let samples = ramp(1_600);
    arbiter.pause(lease, START, true).unwrap();
    arbiter
        .pause(lease, START + 100 * MILLISECOND, false)
        .unwrap();
    arbiter
        .admit(lease, &packet(&samples, 0, Some(START + 100 * MILLISECOND)))
        .unwrap();
    let earlier = arbiter
        .admit(
            lease,
            &packet(&samples, 1_600, Some(START + 50 * MILLISECOND)),
        )
        .unwrap();
    assert_eq!(spans(&earlier), [(800, 1_600)]);
}

#[test]
fn repeated_pause_requests_change_nothing_and_a_reversed_clock_is_reported() {
    let (mut arbiter, lease) = acquired();
    arbiter.pause(lease, START, true).unwrap();
    arbiter.pause(lease, START + MILLISECOND, true).unwrap();
    assert_eq!(
        arbiter.pause(lease, START - 1, false),
        Err(AudioFailure::ClockReversed {
            at_ns: START - 1,
            previous_ns: START,
        })
    );
    assert_eq!(arbiter.is_paused(lease), Ok(true));
    let samples = ramp(160);
    let admitted = arbiter
        .admit(lease, &packet(&samples, 0, Some(START)))
        .unwrap();
    assert!(admitted.segments().is_empty());
}
