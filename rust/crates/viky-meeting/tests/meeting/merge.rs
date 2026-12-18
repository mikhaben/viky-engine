use viky_meeting::{Grid, LabelledWindow, Segment, SpeakerId, Transcript, WindowIndex, merge};

use crate::support::{Microphone, System, segment, summary};

fn raw() -> Vec<Segment> {
    vec![
        segment(4, System, 30.0, 31.0, "system one", None),
        segment(2, System, 0.0, 30.0, "system zero", None),
        segment(3, Microphone, 30.0, 30.5, "microphone one", None),
        segment(1, Microphone, 0.0, 30.0, "microphone zero", None),
    ]
}

fn window(
    source: viky_meeting::Source,
    index: u64,
    bounds: (f64, f64),
    segments: Vec<Segment>,
) -> LabelledWindow {
    LabelledWindow {
        source,
        index: WindowIndex(index),
        start_seconds: bounds.0,
        end_seconds: bounds.1,
        segments,
    }
}

fn texts(segments: &[Segment]) -> Vec<&str> {
    segments.iter().map(Segment::text).collect()
}

#[test]
fn unlabelled_lanes_interleave_by_time_then_source() {
    let merged = merge(&raw(), &[], Grid::DELIVERY);
    assert_eq!(
        merged.iter().map(summary).collect::<Vec<_>>(),
        [
            (Microphone, 0.0, 30.0, "microphone zero".to_owned()),
            (System, 0.0, 30.0, "system zero".to_owned()),
            (Microphone, 30.0, 30.5, "microphone one".to_owned()),
            (System, 30.0, 31.0, "system one".to_owned()),
        ]
    );
}

#[test]
fn a_labelled_window_replaces_only_its_own_lane_and_window() {
    let silent = window(System, 0, (0.0, 30.0), Vec::new());
    let merged = merge(&raw(), std::slice::from_ref(&silent), Grid::DELIVERY);
    assert_eq!(
        texts(&merged),
        ["microphone zero", "microphone one", "system one"]
    );

    let labelled = window(
        Microphone,
        1,
        (30.0, 30.5),
        vec![segment(
            3,
            Microphone,
            30.0,
            30.5,
            "relabelled",
            Some("self"),
        )],
    );
    let merged = merge(&raw(), &[silent, labelled], Grid::DELIVERY);
    assert_eq!(
        texts(&merged),
        ["microphone zero", "relabelled", "system one"]
    );
    assert_eq!(merged[1].id(), raw()[2].id());
    assert_eq!(merged[1].speaker(), Some(&SpeakerId::lane_owner()));
}

#[test]
fn a_raw_start_just_under_an_edge_belongs_to_the_window_it_opens() {
    let silent = window(System, 1, (30.0, 60.0), Vec::new());
    for (start, survives) in [
        (30.0, false),
        (29.999_5, false),
        (29.99, true),
        (59.99, false),
        (60.0, true),
    ] {
        let spoken = [segment(1, System, start, start + 1.0, "spoken", None)];
        let merged = merge(&spoken, std::slice::from_ref(&silent), Grid::DELIVERY);
        assert_eq!(!merged.is_empty(), survives, "raw start {start}");
    }
}

#[test]
fn equal_times_order_by_source_then_identity() {
    let merged = merge(
        &[
            segment(9, System, 1.0, 2.0, "third", None),
            segment(8, Microphone, 1.0, 2.0, "second", None),
            segment(5, Microphone, 1.0, 2.0, "first", None),
            segment(1, System, 1.0, 3.0, "last", None),
        ],
        &[],
        Grid::DELIVERY,
    );
    assert_eq!(texts(&merged), ["first", "second", "third", "last"]);
}

#[test]
fn a_rename_reaches_windows_that_arrive_before_and_after_it() {
    let voice = |id, index: u64, speaker| {
        let start = index as f64 * 30.0;
        window(
            System,
            index,
            (start, start + 30.0),
            vec![segment(
                id,
                System,
                start,
                start + 1.0,
                "spoken",
                Some(speaker),
            )],
        )
    };
    let mut transcript = Transcript::new(Grid::DELIVERY);
    transcript.add_window(voice(1, 0, "voice"));
    transcript.rename_speaker(&SpeakerId::new("voice"), &SpeakerId::new("guest"));
    transcript.rename_speaker(&SpeakerId::new("guest"), &SpeakerId::new("maria"));
    transcript.add_window(voice(2, 1, "voice"));
    transcript.add_window(voice(3, 2, "other"));

    let merged = transcript.merged();
    let speakers: Vec<_> = merged
        .iter()
        .map(|segment| segment.speaker().map(SpeakerId::as_str))
        .collect();
    assert_eq!(speakers, [Some("maria"), Some("maria"), Some("other")]);
}
