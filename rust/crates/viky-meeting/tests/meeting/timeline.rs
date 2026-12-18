use viky_meeting::{LaneTimeline, Request, TimelineError};

use crate::support::{Meeting, Microphone, SECOND, System, live, requests};

#[test]
fn both_lanes_keep_their_place_on_one_clock() {
    let mut meeting = Meeting::recording(live());
    let mut effects = Vec::new();
    for (source, host_seconds, count, value) in [
        (System, 10.0, SECOND, 0.5),
        (Microphone, 10.0, SECOND / 2, 0.25),
        (System, 11.0 - 1.0 / 16_000.0, 1, -0.5),
        (System, 40.0, SECOND, 0.5),
        (Microphone, 40.0, SECOND / 2, 0.25),
    ] {
        effects.extend(meeting.capture(source, host_seconds, count, value));
    }

    let archived: Vec<_> = requests(&effects)
        .into_iter()
        .filter_map(|request| match request {
            Request::AppendArchive {
                source,
                start_sample,
                samples,
            } => Some((source, start_sample, samples.len(), samples[0])),
            _ => None,
        })
        .collect();
    assert_eq!(
        archived,
        [
            (System, 0, 16_000, 0.5),
            (Microphone, 0, 8_000, 0.25),
            (System, 16_000, 1, -0.5),
            (System, 480_000, 16_000, 0.5),
            (Microphone, 480_000, 8_000, 0.25),
        ]
    );
}

#[test]
fn a_gap_is_kept_as_silence_between_packets() {
    let mut lane = LaneTimeline::new(5.0);
    assert_eq!(lane.place(5.0, 5.1, 1_600), Ok(0));
    assert_eq!(lane.place(7.0, 7.1, 1_600), Ok(32_000));
}

#[test]
fn a_packet_that_cannot_be_placed_is_refused_by_name() {
    let placed = || {
        let mut lane = LaneTimeline::new(10.0);
        assert_eq!(lane.place(11.0, 12.0, SECOND), Ok(16_000));
        lane
    };
    assert_eq!(
        placed().place(9.0, 10.0, SECOND),
        Err(TimelineError::BeforeOrigin)
    );
    assert_eq!(
        placed().place(13.0, 12.5, SECOND),
        Err(TimelineError::InvalidRange)
    );
    assert_eq!(
        placed().place(f64::NAN, 13.0, SECOND),
        Err(TimelineError::InvalidRange)
    );
    assert_eq!(
        placed().place(12.0 - 2.0 / 16_000.0, 13.0, SECOND),
        Ok(32_000)
    );
    assert_eq!(
        placed().place(12.0 - 3.0 / 16_000.0, 13.0, SECOND),
        Err(TimelineError::ReversedOrOverlapping)
    );
}

#[test]
fn repeated_one_sample_overlaps_never_rewind_the_lane() {
    let mut lane = LaneTimeline::new(0.0);
    let mut previous_end = 0;
    for packet in 0..1_000_u32 {
        let host_start = f64::from(packet) * 1_599.0 / 16_000.0;
        let start = lane
            .place(host_start, host_start + 0.1, 1_600)
            .unwrap_or_else(|error| panic!("packet {packet}: {error}"));
        assert!(start >= previous_end, "packet {packet} rewound to {start}");
        previous_end = start + 1_600;
    }
}
