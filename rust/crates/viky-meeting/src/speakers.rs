use std::collections::BTreeSet;

use crate::segment::{SpeakerId, SpeakerProfile};
use crate::turns::SlotSpan;

const SPEECH_THRESHOLD: f32 = 0.5;
const MINIMUM_RUN_SECONDS: f64 = 0.2;
pub const MAXIMUM_COSINE_DISTANCE: f32 = 0.35;

#[derive(Clone, Copy, Debug)]
struct FrameRun {
    slot: usize,
    start_frame: u64,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Activity {
    pub closed: Vec<SlotSpan>,
    pub solo: Vec<SlotSpan>,
}

#[derive(Clone, Debug)]
pub struct ActivityTracker {
    slot_count: usize,
    frame_seconds: f64,
    frame_count: u64,
    open: Option<FrameRun>,
}

impl ActivityTracker {
    pub fn new(slot_count: usize, frame_seconds: f64) -> Option<Self> {
        (slot_count > 0 && frame_seconds.is_finite() && frame_seconds > 0.0).then_some(Self {
            slot_count,
            frame_seconds,
            frame_count: 0,
            open: None,
        })
    }

    pub fn finalized_seconds(&self) -> f64 {
        self.seconds(self.frame_count)
    }

    pub fn open_run(&self) -> Option<SlotSpan> {
        self.open.map(|run| self.span(run, self.frame_count))
    }

    pub fn consume(&mut self, probabilities: &[f32]) -> Option<Activity> {
        if !probabilities.len().is_multiple_of(self.slot_count) {
            return None;
        }
        let mut activity = Activity::default();
        let mut solo: Option<FrameRun> = None;
        for frame in probabilities.chunks_exact(self.slot_count) {
            let speaking = speaking_slots(frame);
            if speaking.loudest != self.open.map(|run| run.slot) {
                activity.closed.extend(self.close_open_run());
                self.open = speaking.loudest.map(|slot| FrameRun {
                    slot,
                    start_frame: self.frame_count,
                });
            }
            if speaking.alone != solo.map(|run| run.slot) {
                activity
                    .solo
                    .extend(solo.map(|run| self.span(run, self.frame_count)));
                solo = speaking.alone.map(|slot| FrameRun {
                    slot,
                    start_frame: self.frame_count,
                });
            }
            self.frame_count += 1;
        }
        activity
            .solo
            .extend(solo.map(|run| self.span(run, self.frame_count)));
        Some(activity)
    }

    pub fn finish(&mut self) -> Option<SlotSpan> {
        self.close_open_run()
    }

    fn close_open_run(&mut self) -> Option<SlotSpan> {
        let run = self.open.take()?;
        let minimum_frames = (MINIMUM_RUN_SECONDS / self.frame_seconds).round() as u64;
        (self.frame_count - run.start_frame >= minimum_frames)
            .then(|| self.span(run, self.frame_count))
    }

    fn span(&self, run: FrameRun, end_frame: u64) -> SlotSpan {
        SlotSpan {
            slot: run.slot,
            start_seconds: self.seconds(run.start_frame),
            end_seconds: self.seconds(end_frame),
        }
    }

    fn seconds(&self, frame: u64) -> f64 {
        let frames_per_second = 1.0 / self.frame_seconds;
        frame as f64 / frames_per_second
    }
}

struct Speaking {
    loudest: Option<usize>,
    alone: Option<usize>,
}

fn speaking_slots(frame: &[f32]) -> Speaking {
    let mut loudest: Option<(usize, f32)> = None;
    let mut count = 0;
    for (slot, &probability) in frame.iter().enumerate() {
        if probability < SPEECH_THRESHOLD || probability.is_nan() {
            continue;
        }
        count += 1;
        if loudest.is_none_or(|(_, best)| probability > best) {
            loudest = Some((slot, probability));
        }
    }
    let loudest = loudest.map(|(slot, _)| slot);
    Speaking {
        loudest,
        alone: loudest.filter(|_| count == 1),
    }
}

pub fn best_match<'a>(
    embedding: &[f32],
    profiles: &'a [SpeakerProfile],
    claimed: &BTreeSet<SpeakerId>,
) -> Option<&'a SpeakerProfile> {
    let mut best: Option<(&SpeakerProfile, f32)> = None;
    for profile in profiles {
        if claimed.contains(&profile.id) {
            continue;
        }
        let Some(distance) = cosine_distance(embedding, &profile.embedding) else {
            continue;
        };
        let nearer = best.is_none_or(|(_, nearest)| distance < nearest);
        if distance <= MAXIMUM_COSINE_DISTANCE && nearer {
            best = Some((profile, distance));
        }
    }
    best.map(|(profile, _)| profile)
}

pub fn cosine_distance(left: &[f32], right: &[f32]) -> Option<f32> {
    if left.len() != right.len() {
        return None;
    }
    let dot: f32 = left.iter().zip(right).map(|(a, b)| a * b).sum();
    let norms = norm(left) * norm(right);
    (norms > 0.0).then_some(1.0 - dot / norms)
}

pub(crate) fn normalized(mut vector: Vec<f32>) -> Vec<f32> {
    let norm = norm(&vector);
    if norm > 0.0 {
        for value in &mut vector {
            *value /= norm;
        }
    }
    vector
}

fn norm(vector: &[f32]) -> f32 {
    vector.iter().map(|value| value * value).sum::<f32>().sqrt()
}
