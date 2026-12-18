#![forbid(unsafe_code)]

use std::ops::Range;

use viky_stt::{gap_marker, is_gap_marker, plan_segments};

const RATE: f64 = 1_000.0;

fn whole(samples: usize) -> Vec<Range<usize>> {
    std::iter::once(0..samples).collect()
}

fn square_wave(seconds: usize) -> Vec<f32> {
    (0..seconds * 1_000)
        .map(|index| if index % 2 == 0 { 0.5 } else { -0.5 })
        .collect()
}

#[test]
fn a_take_within_the_limit_is_one_part() {
    assert_eq!(
        plan_segments(&square_wave(600), RATE, 600.0),
        whole(600_000)
    );
    assert_eq!(plan_segments(&[], 16_000.0, 600.0), whole(0));
}

#[test]
fn the_cut_lands_in_the_pause_before_the_limit() {
    let mut samples = square_wave(700);
    let pause = 585_000..585_400;
    samples[pause.clone()].fill(0.0);
    let ranges = plan_segments(&samples, RATE, 600.0);
    assert_eq!(ranges.len(), 2);
    assert!(pause.contains(&ranges[0].end), "{ranges:?}");
    assert_eq!(ranges[1], ranges[0].end..700_000);
}

#[test]
fn a_take_with_no_pause_still_covers_every_sample_within_the_limit() {
    let ranges = plan_segments(&square_wave(1_900), RATE, 600.0);
    assert_eq!(ranges.len(), 4);
    assert_eq!(ranges[0].start, 0);
    assert_eq!(ranges[3].end, 1_900_000);
    assert!(ranges.windows(2).all(|pair| pair[0].end == pair[1].start));
    assert!(
        ranges
            .iter()
            .all(|range| !range.is_empty() && range.len() <= 600_000)
    );
}

#[test]
fn an_inadmissible_limit_or_rate_does_not_split() {
    let samples = square_wave(10);
    for limit in [0.0, f64::NAN, f64::INFINITY, 0.5, -600.0] {
        assert_eq!(plan_segments(&samples, RATE, limit), whole(10_000));
    }
    for rate in [0.0, -1.0, f64::NAN, f64::INFINITY] {
        assert_eq!(plan_segments(&samples, rate, 1.0), whole(10_000));
    }
}

#[test]
fn a_search_window_shorter_than_the_quiet_stretch_cuts_at_the_limit() {
    assert_eq!(plan_segments(&[0.5; 4], 1.0, 1.0), [0..1, 1..2, 2..3, 3..4]);
}

#[test]
fn the_gap_marker_names_the_span() {
    assert_eq!(gap_marker(602.0, 1_205.0), "[untranscribed 10:02–20:05]");
    assert_eq!(
        gap_marker(3_600.0, 4_205.0),
        "[untranscribed 1:00:00–1:10:05]"
    );
    assert_eq!(gap_marker(0.0, 9.3), "[untranscribed 0:00–0:09]");
}

#[test]
fn only_the_exact_marker_grammar_matches() {
    for marker in [
        "[untranscribed 10:02–20:05]",
        "[untranscribed 1:00:00–1:10:05]",
        "[untranscribed 59:00–1:09:00]",
    ] {
        assert!(is_gap_marker(marker), "{marker}");
    }
    for spoken in [
        "[untranscribed soon]",
        "[music]",
        "[untranscribed 10:02-20:05]",
        "[untranscribed 10:62–20:05]",
        "[untranscribed 60:00–61:00]",
        "[untranscribed 10:02–20:05] ",
        "[untranscribed 10:02–20:05–30:00]",
    ] {
        assert!(!is_gap_marker(spoken), "{spoken}");
    }
}
