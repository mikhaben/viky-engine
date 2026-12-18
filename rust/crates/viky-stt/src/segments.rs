use std::ops::Range;

use crate::failure::Failure;
use crate::join::JoinStyle;
use crate::transcript::{Completion, Segment, SegmentOutcome, Transcript, TranscriptState};

pub const DEFAULT_SEGMENT_SECONDS: f64 = 600.0;
pub const LONGEST_SEGMENT_SECONDS: f64 = 1200.0;
pub const GAP_MARKER_PREFIX: &str = "[untranscribed ";

const SEARCH_SECONDS: f64 = 30.0;
const QUIET_SECONDS: f64 = 0.3;
const HOP_SECONDS: f64 = 0.05;
const SILENCE_FLOOR_DBFS: f32 = -45.0;

pub fn plan_segments(samples: &[f32], sample_rate: f64, segment_seconds: f64) -> Vec<Range<usize>> {
    let limit = segment_seconds * sample_rate;
    let admissible = sample_rate.is_finite()
        && sample_rate > 0.0
        && segment_seconds.is_finite()
        && segment_seconds >= 1.0
        && limit >= 1.0;
    let mut ranges = Vec::new();
    let mut start = 0;
    if admissible && limit < samples.len() as f64 {
        let longest = limit as usize;
        let search = (SEARCH_SECONDS * sample_rate) as usize;
        let quiet = ((QUIET_SECONDS * sample_rate) as usize).max(1);
        let hop = ((HOP_SECONDS * sample_rate) as usize).max(1);
        while samples.len() - start > longest {
            let upper = start + longest;
            let lower = (start + 1).max(upper.saturating_sub(search));
            let cut = if upper - lower < quiet {
                upper
            } else {
                lower + quietest_offset(&samples[lower..upper], quiet, hop)
            };
            ranges.push(start..cut);
            start = cut;
        }
    }
    ranges.push(start..samples.len());
    ranges
}

fn quietest_offset(samples: &[f32], quiet: usize, hop: usize) -> usize {
    let mut energy = Vec::with_capacity(samples.len() + 1);
    let mut total = 0.0_f64;
    energy.push(total);
    for sample in samples {
        total += f64::from(*sample) * f64::from(*sample);
        energy.push(total);
    }
    let mut best = 0;
    let mut best_score = f64::INFINITY;
    for start in (0..=samples.len() - quiet).step_by(hop) {
        let score = energy[start + quiet] - energy[start];
        if score <= best_score {
            best_score = score;
            best = start;
        }
    }
    best + quiet / 2
}

pub fn gap_marker(start_seconds: f64, end_seconds: f64) -> String {
    format!(
        "{GAP_MARKER_PREFIX}{}]",
        time_range(start_seconds, end_seconds)
    )
}

pub fn time_range(start_seconds: f64, end_seconds: f64) -> String {
    format!("{}–{}", timestamp(start_seconds), timestamp(end_seconds))
}

fn timestamp(seconds: f64) -> String {
    let total = if seconds.is_finite() {
        seconds.max(0.0) as u64
    } else {
        0
    };
    let (hours, minutes, seconds) = (total / 3600, total % 3600 / 60, total % 60);
    if hours > 0 {
        format!("{hours}:{minutes:02}:{seconds:02}")
    } else {
        format!("{minutes}:{seconds:02}")
    }
}

pub fn is_gap_marker(text: &str) -> bool {
    text.strip_prefix(GAP_MARKER_PREFIX)
        .and_then(|rest| rest.strip_suffix(']'))
        .and_then(|span| span.split_once('–'))
        .is_some_and(|(start, end)| is_timestamp(start) && is_timestamp(end))
}

fn is_timestamp(text: &str) -> bool {
    let fields: Vec<&str> = text.split(':').collect();
    match fields.as_slice() {
        [minutes, seconds] => {
            let single_digit = minutes.len() == 1 && is_digits(minutes);
            let two_digits = is_sexagesimal(minutes) && !minutes.starts_with('0');
            (single_digit || two_digits) && is_sexagesimal(seconds)
        }
        [hours, minutes, seconds] => {
            is_digits(hours)
                && !hours.starts_with('0')
                && is_sexagesimal(minutes)
                && is_sexagesimal(seconds)
        }
        _ => false,
    }
}

fn is_digits(text: &str) -> bool {
    !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit())
}

fn is_sexagesimal(text: &str) -> bool {
    text.len() == 2 && is_digits(text) && text < "60"
}

pub(crate) fn silence_floor() -> f32 {
    10.0_f32.powf(SILENCE_FLOOR_DBFS / 20.0)
}

pub(crate) fn peak(samples: &[f32]) -> f32 {
    samples
        .iter()
        .fold(0.0, |peak, sample| sample.abs().max(peak))
}

pub(crate) fn assemble(segments: Vec<Segment>, join: JoinStyle) -> Completion {
    let failures: Vec<(&Segment, &Failure)> = segments
        .iter()
        .filter_map(|segment| match &segment.outcome {
            SegmentOutcome::Failed(failure) => Some((segment, failure)),
            SegmentOutcome::Transcribed { .. } | SegmentOutcome::SkippedSilent => None,
        })
        .collect();
    if failures.len() > segments.len() / 2
        && let Some((segment, failure)) = failures.first()
    {
        let mut take = (*failure).clone();
        take.message = format!(
            "{} of {} parts failed — part {} ({}): {}",
            failures.len(),
            segments.len(),
            segment.index + 1,
            time_range(segment.start_seconds, segment.end_seconds),
            failure.message
        );
        return Completion::Failed(take);
    }
    Completion::Transcribed(final_transcript(segments, join))
}

pub(crate) fn final_transcript(segments: Vec<Segment>, join: JoinStyle) -> Transcript {
    let mut text = String::new();
    let mut language = None;
    for segment in &segments {
        match &segment.outcome {
            SegmentOutcome::Transcribed {
                text: part,
                language: reported,
            } => {
                join.append(&mut text, part);
                language = language.or_else(|| reported.clone());
            }
            SegmentOutcome::Failed(_) => join.append(
                &mut text,
                &gap_marker(segment.start_seconds, segment.end_seconds),
            ),
            SegmentOutcome::SkippedSilent => {}
        }
    }
    Transcript {
        text,
        state: TranscriptState::Final,
        language,
        confidence: None,
        words: None,
        segments: Some(segments),
    }
}
