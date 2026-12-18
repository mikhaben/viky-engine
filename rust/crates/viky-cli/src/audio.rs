use std::error::Error;
use std::fmt::Debug;

use viky_audio::{
    Arbiter, AudioFailure, Busy, DeviceId, Gap, GraphEpoch, Lease, NANOS_PER_SAMPLE, OwnerId,
    Packet, Segment,
};

type Outcome = Result<(), Box<dyn Error>>;

const CAPTURE_START_NS: u64 = 1_000_000_000;
const FIRST_GRAPH: GraphEpoch = GraphEpoch(1);
const REBUILT_GRAPH: GraphEpoch = GraphEpoch(2);

pub(crate) fn run() -> Outcome {
    let microphone = "fixture-microphone";
    let headset = "fixture-headset";
    let device = DeviceId::new(microphone);
    let first_owner = OwnerId(1);
    let next_owner = OwnerId(2);
    let mut arbiter = Arbiter::new();
    let first = arbiter.acquire(device.clone(), first_owner)?;
    let busy = Busy {
        device: device.clone(),
        owner: first_owner,
    };
    check(
        "acquire while input is open",
        arbiter.acquire(device.clone(), next_owner),
        Err(busy.clone()),
    )?;

    let packet = Packet {
        device: microphone,
        epoch: FIRST_GRAPH,
        start_sample: 100,
        captured_at_ns: Some(CAPTURE_START_NS),
        samples: &[
            0.0, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, -0.125, -0.25, -0.375, -0.5,
        ],
    };
    for (sample, paused) in [(2, true), (3, false), (6, true), (9, false)] {
        let edge = CAPTURE_START_NS + sample * NANOS_PER_SAMPLE + NANOS_PER_SAMPLE / 2;
        arbiter.pause(first, edge, paused)?;
    }
    check(
        "wrong device across pause edges",
        arbiter.admit(
            first,
            &Packet {
                device: headset,
                ..packet
            },
        ),
        Err(AudioFailure::WrongDevice {
            leased: device.clone(),
            packet: DeviceId::new(headset),
        }),
    )?;
    check_paused_audio(&mut arbiter, first, &packet)?;

    let after_pause = Packet {
        start_sample: 112,
        captured_at_ns: Some(CAPTURE_START_NS + 12 * NANOS_PER_SAMPLE),
        samples: &[-0.625, -0.75],
        ..packet
    };
    check_graph_rebuild(&mut arbiter, first, after_pause)?;

    arbiter.revoke(first);
    let successor_packet = Packet {
        epoch: REBUILT_GRAPH,
        start_sample: 114,
        captured_at_ns: Some(CAPTURE_START_NS + 14 * NANOS_PER_SAMPLE),
        samples: &[0.875, -0.875],
        ..after_pause
    };
    check(
        "packet from a revoked input",
        arbiter.admit(first, &successor_packet),
        Err(AudioFailure::StaleLease),
    )?;
    check(
        "acquire while input closes",
        arbiter.acquire(device.clone(), next_owner),
        Err(busy),
    )?;
    arbiter.release(first);
    let next = arbiter.acquire(device, next_owner)?;

    arbiter.release(first);
    arbiter.revoke(first);
    check(
        "late pause",
        arbiter.pause(first, CAPTURE_START_NS + 14 * NANOS_PER_SAMPLE, true),
        Err(AudioFailure::StaleLease),
    )?;
    check(
        "late device event",
        arbiter.retire_graph(first, REBUILT_GRAPH),
        Err(AudioFailure::StaleLease),
    )?;
    check(
        "late owner's packet",
        arbiter.admit(first, &successor_packet),
        Err(AudioFailure::StaleLease),
    )?;
    check("successor pause state", arbiter.is_paused(next), Ok(false))?;
    let successor = arbiter.admit(next, &successor_packet)?;
    check(
        "successor audio after late owner operations",
        successor
            .audio()
            .map(|(_, samples)| samples)
            .collect::<Vec<_>>(),
        vec![successor_packet.samples],
    )?;
    check("active leases after handoff", arbiter.live_leases(), 1)?;
    arbiter.release(next);
    check("active leases after release", arbiter.live_leases(), 0)?;
    println!("lease_order=first,busy,revoked,busy,released,successor,released late_owner=rejected");
    Ok(())
}

fn check_paused_audio(arbiter: &mut Arbiter, lease: Lease, packet: &Packet<'_>) -> Outcome {
    let admitted = arbiter.admit(lease, packet)?;
    let pause_gap = Some(Gap {
        paused: true,
        ..Gap::default()
    });
    check(
        "sample spans after two pauses with partial-sample edges",
        admitted.segments(),
        &[
            Segment {
                start_sample: 100,
                captured_at_ns: Some(CAPTURE_START_NS),
                range: 0..2,
                gap: None,
            },
            Segment {
                start_sample: 104,
                captured_at_ns: Some(CAPTURE_START_NS + 4 * NANOS_PER_SAMPLE),
                range: 4..6,
                gap: pause_gap,
            },
            Segment {
                start_sample: 110,
                captured_at_ns: Some(CAPTURE_START_NS + 10 * NANOS_PER_SAMPLE),
                range: 10..12,
                gap: pause_gap,
            },
        ],
    )?;
    let heard: Vec<f32> = admitted
        .audio()
        .flat_map(|(_, samples)| samples.iter().copied())
        .collect();
    check(
        "admitted sample values",
        heard.as_slice(),
        &[0.0, 0.125, 0.5, 0.625, -0.375, -0.5],
    )?;
    let ranges: Vec<_> = admitted
        .audio()
        .map(|(segment, samples)| segment.start_sample..segment.start_sample + samples.len() as i64)
        .collect();
    println!("admitted={ranges:?} samples={}", heard.len());
    Ok(())
}

fn check_graph_rebuild(arbiter: &mut Arbiter, lease: Lease, packet: Packet<'_>) -> Outcome {
    arbiter.retire_graph(lease, FIRST_GRAPH)?;
    check(
        "old graph packet before the replacement arrives",
        arbiter.admit(lease, &packet),
        Err(AudioFailure::StaleGraph {
            packet: FIRST_GRAPH,
            oldest_admissible: REBUILT_GRAPH,
        }),
    )?;
    let rebuilt = Packet {
        epoch: REBUILT_GRAPH,
        ..packet
    };
    let admitted = arbiter.admit(lease, &rebuilt)?;
    check(
        "rebuilt graph discontinuity",
        admitted.segments(),
        &[Segment {
            start_sample: rebuilt.start_sample,
            captured_at_ns: rebuilt.captured_at_ns,
            range: 0..rebuilt.samples.len(),
            gap: Some(Gap {
                graph_changed: true,
                ..Gap::default()
            }),
        }],
    )?;
    println!("wrong_device=rejected stale_graph=rejected rebuilt_graph=admitted");
    Ok(())
}

fn check<T: Debug + PartialEq>(label: &str, actual: T, expected: T) -> Outcome {
    if actual == expected {
        Ok(())
    } else {
        Err(format!("{label}: expected {expected:?}, got {actual:?}").into())
    }
}
