use std::collections::{BTreeMap, BTreeSet};

use crate::segment::{LabelledWindow, Segment, SpeakerId, WindowIndex};
use crate::timeline::Grid;

pub fn merge(raw: &[Segment], windows: &[LabelledWindow], grid: Grid) -> Vec<Segment> {
    let labelled: BTreeSet<_> = windows
        .iter()
        .map(|window| (window.source, window.index))
        .collect();
    let mut merged: Vec<Segment> = raw
        .iter()
        .filter(|segment| !labelled.contains(&(segment.source(), raw_window(segment, grid))))
        .chain(windows.iter().flat_map(|window| &window.segments))
        .cloned()
        .collect();
    merged.sort_by(Segment::transcript_order);
    merged
}

fn raw_window(segment: &Segment, grid: Grid) -> WindowIndex {
    const EDGE_TOLERANCE_SECONDS: f64 = 0.001;
    WindowIndex(((segment.start_seconds() + EDGE_TOLERANCE_SECONDS) / grid.seconds()) as u64)
}

#[derive(Clone, Debug)]
pub struct Transcript {
    grid: Grid,
    raw: Vec<Segment>,
    windows: Vec<LabelledWindow>,
    renames: BTreeMap<SpeakerId, SpeakerId>,
}

impl Transcript {
    pub fn new(grid: Grid) -> Self {
        Self {
            grid,
            raw: Vec::new(),
            windows: Vec::new(),
            renames: BTreeMap::new(),
        }
    }

    pub fn add_raw(&mut self, segment: Segment) {
        self.raw.push(segment);
    }

    pub fn add_window(&mut self, mut window: LabelledWindow) {
        for segment in &mut window.segments {
            let renamed = segment.speaker().and_then(|id| self.renames.get(id));
            if let Some(speaker) = renamed.cloned() {
                segment.set_speaker(speaker);
            }
        }
        self.windows.push(window);
    }

    pub fn rename_speaker(&mut self, from: &SpeakerId, to: &SpeakerId) {
        if from == to {
            return;
        }
        for target in self.renames.values_mut() {
            if target == from {
                *target = to.clone();
            }
        }
        self.renames.insert(from.clone(), to.clone());
        for segment in &mut self.raw {
            segment.rename_speaker(from, to);
        }
        for window in &mut self.windows {
            window.rename_speaker(from, to);
        }
    }

    pub fn raw(&self) -> &[Segment] {
        &self.raw
    }

    pub fn windows(&self) -> &[LabelledWindow] {
        &self.windows
    }

    pub fn merged(&self) -> Vec<Segment> {
        merge(&self.raw, &self.windows, self.grid)
    }
}
