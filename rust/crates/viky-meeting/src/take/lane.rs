use crate::failure::LaneFailures;
use crate::labeller::LaneLabeller;
use crate::protocol::{LaneConfig, LaneOutcome, SourceState};
use crate::recognition::Recognition;
use crate::segment::{IdSource, LabelledWindow, Source, WindowIndex};
use crate::timeline::{Grid, LaneTimeline};

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Capture {
    Unopened,
    Opening,
    Open,
    Closing,
    Closed,
}

#[derive(Debug)]
pub(super) enum Labelling {
    Running(Box<LaneLabeller>),
    Finished { end_seconds: f64 },
    Stopped,
}

#[derive(Debug)]
pub(super) struct Lane {
    pub(super) source: Source,
    pub(super) is_configured: bool,
    pub(super) is_prepared: bool,
    pub(super) grid: Grid,
    pub(super) timeline: LaneTimeline,
    pub(super) recognition: Recognition,
    pub(super) labelling: Option<Labelling>,
    pub(super) capture: Capture,
    pub(super) delivers_audio: bool,
    pub(super) failures: LaneFailures,
    pub(super) saw_signal: bool,
    pub(super) archive_has_frames: Option<bool>,
    pub(super) refuses_archive: bool,
    pub(super) last_level_at: Option<f64>,
    pub(super) last_state: Option<SourceState>,
}

impl Lane {
    pub(super) fn new(
        source: Source,
        config: Option<LaneConfig>,
        origin_seconds: f64,
        ids: IdSource,
    ) -> Self {
        Self {
            source,
            is_configured: config.is_some(),
            is_prepared: false,
            grid: config
                .and_then(|lane| Grid::new(lane.window_seconds))
                .unwrap_or(Grid::DELIVERY),
            timeline: LaneTimeline::new(origin_seconds),
            recognition: Recognition::new(source, ids),
            labelling: None,
            capture: Capture::Unopened,
            delivers_audio: false,
            failures: LaneFailures::default(),
            saw_signal: false,
            archive_has_frames: None,
            refuses_archive: false,
            last_level_at: None,
            last_state: None,
        }
    }

    pub(super) fn labels_are_running(&self) -> bool {
        matches!(self.labelling, Some(Labelling::Running(_)))
    }

    pub(super) fn outcome(&self) -> LaneOutcome {
        match (self.is_configured, self.saw_signal, self.failures.primary()) {
            (false, _, _) => LaneOutcome::Off,
            (true, false, _) => LaneOutcome::Empty,
            (true, true, None) => LaneOutcome::Captured,
            (true, true, Some(_)) => LaneOutcome::Truncated,
        }
    }

    pub(super) fn labels_cover_the_lane(&self, windows: &[LabelledWindow]) -> Option<bool> {
        let Labelling::Finished { end_seconds } = *self.labelling.as_ref()? else {
            return Some(false);
        };
        let mut expected = WindowIndex(0);
        let mut covered_seconds = 0.0;
        for window in windows.iter().filter(|window| window.source == self.source) {
            if window.index != expected {
                return Some(false);
            }
            expected = expected.next();
            covered_seconds = window.end_seconds;
        }
        Some(covered_seconds >= end_seconds)
    }
}
