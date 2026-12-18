use std::collections::{BTreeMap, VecDeque};

use crate::failure::{Failure, FailureModule, code, lane_failure};
use crate::hallucination::is_silence_filler;
use crate::segment::{IdSource, Segment, Source, WindowIndex};
use crate::timeline::seconds_at;

pub const RECOGNITION_FEED_CAPACITY_SAMPLES: usize = 32_768;
pub const MAXIMUM_UNSETTLED_WINDOWS: usize = 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextState {
    Preview,
    Locked,
    Final,
}

#[derive(Debug)]
struct Window {
    index: WindowIndex,
    first_sample: u64,
    end_sample: u64,
    fed_samples: u64,
    absolute_sum: f64,
    locked: String,
    settled: bool,
}

impl Window {
    fn segment(&self, source: Source, ids: &mut IdSource) -> Option<Segment> {
        if self.fed_samples == 0 {
            return None;
        }
        let mean_absolute = self.absolute_sum / self.fed_samples as f64;
        if is_silence_filler(&self.locked, mean_absolute) {
            return None;
        }
        Segment::new(
            ids.next_id(),
            source,
            seconds_at(self.first_sample),
            seconds_at(self.end_sample),
            &self.locked,
            None,
        )
    }
}

#[derive(Debug, Default)]
pub(crate) struct Recognized {
    pub(crate) preview: Option<String>,
    pub(crate) segments: Vec<Segment>,
}

#[derive(Debug)]
pub(crate) struct Recognition {
    source: Source,
    ids: IdSource,
    windows: VecDeque<Window>,
    streams: BTreeMap<WindowIndex, usize>,
    current: Option<WindowIndex>,
    feeding: bool,
}

impl Recognition {
    pub(crate) fn new(source: Source, ids: IdSource) -> Self {
        Self {
            source,
            ids,
            windows: VecDeque::new(),
            streams: BTreeMap::new(),
            current: None,
            feeding: false,
        }
    }

    pub(crate) fn open(&mut self, index: WindowIndex, first_sample: u64, end_sample: u64) {
        self.windows.push_back(Window {
            index,
            first_sample,
            end_sample,
            fed_samples: 0,
            absolute_sum: 0.0,
            locked: String::new(),
            settled: false,
        });
        self.streams.insert(index, 0);
        self.current = Some(index);
        self.feeding = true;
    }

    pub(crate) fn open_complete(&mut self, index: WindowIndex, first_sample: u64, samples: &[f32]) {
        self.open(index, first_sample, first_sample + samples.len() as u64);
        self.record_audio(first_sample, samples);
        self.feeding = false;
    }

    pub(crate) fn feeding_window(&self) -> Option<WindowIndex> {
        self.current.filter(|_| self.feeding)
    }

    pub(crate) fn stop_feeding(&mut self) -> Option<WindowIndex> {
        let window = self
            .feeding_window()
            .filter(|window| self.streams.contains_key(window));
        self.feeding = false;
        window
    }

    pub(crate) fn unsettled_windows(&self) -> usize {
        self.windows.iter().filter(|window| !window.settled).count()
    }

    pub(crate) fn has_open_streams(&self) -> bool {
        !self.streams.is_empty()
    }

    pub(crate) fn record_audio(&mut self, first_sample: u64, samples: &[f32]) {
        let Some(window) = self.windows.back_mut().filter(|window| !window.settled) else {
            return;
        };
        let end_sample = first_sample + samples.len() as u64;
        if window.fed_samples == 0 {
            window.first_sample = first_sample;
            window.end_sample = end_sample;
        } else {
            window.end_sample = window.end_sample.max(end_sample);
        }
        window.fed_samples += samples.len() as u64;
        window.absolute_sum += samples
            .iter()
            .map(|sample| f64::from(sample.abs()))
            .sum::<f64>();
    }

    pub(crate) fn reserve(&mut self, index: WindowIndex, asked: usize) -> Result<(), Failure> {
        let Some(buffered) = self.streams.get_mut(&index) else {
            return Err(lane_failure(
                FailureModule::Stt,
                code::ENDED_EARLY,
                self.source,
                format!(
                    "recognition of window {} ended while audio was still arriving",
                    index.0
                ),
            ));
        };
        if *buffered + asked > RECOGNITION_FEED_CAPACITY_SAMPLES {
            return Err(Failure::audio_overflow(
                FailureModule::Stt,
                RECOGNITION_FEED_CAPACITY_SAMPLES,
                *buffered,
                asked,
            ));
        }
        *buffered += asked;
        Ok(())
    }

    pub(crate) fn consumed(&mut self, index: WindowIndex, samples: usize) {
        if let Some(buffered) = self.streams.get_mut(&index) {
            *buffered = buffered.saturating_sub(samples);
        }
    }

    pub(crate) fn accept(
        &mut self,
        index: WindowIndex,
        text: &str,
        state: TextState,
    ) -> Result<Recognized, Failure> {
        let incoming = text.split_whitespace().collect::<Vec<_>>().join(" ");
        let Some(window) = self.windows.iter_mut().find(|window| window.index == index) else {
            if self.current.is_some_and(|latest| index <= latest) {
                return Ok(Recognized::default());
            }
            return Err(lane_failure(
                FailureModule::Stt,
                code::UNKNOWN_WINDOW,
                self.source,
                format!("a result referenced window {}, which never opened", index.0),
            ));
        };
        if window.settled {
            return Ok(Recognized::default());
        }
        if state == TextState::Final {
            window.locked = incoming;
            window.settled = true;
            return Ok(Recognized {
                preview: None,
                segments: self.release_settled(),
            });
        }
        if !incoming.starts_with(&window.locked) {
            return Err(lane_failure(
                FailureModule::Stt,
                code::NON_CUMULATIVE,
                self.source,
                format!("window {} retracted text it had locked", index.0),
            ));
        }
        if state == TextState::Locked {
            window.locked.clone_from(&incoming);
        }
        Ok(Recognized {
            preview: (!incoming.is_empty()).then_some(incoming),
            segments: Vec::new(),
        })
    }

    pub(crate) fn end_stream(&mut self, index: WindowIndex) -> Option<StreamEnd> {
        self.streams.remove(&index)?;
        let unsettled = self
            .windows
            .iter_mut()
            .find(|window| window.index == index && !window.settled);
        let lost_text = unsettled.is_some_and(|window| {
            window.settled = true;
            window.fed_samples > 0
        });
        Some(StreamEnd {
            lost_text,
            segments: self.release_settled(),
        })
    }

    pub(crate) fn abandon(&mut self) -> Vec<Segment> {
        self.feeding = false;
        self.streams.clear();
        for window in &mut self.windows {
            window.settled = true;
        }
        self.release_settled()
    }

    fn release_settled(&mut self) -> Vec<Segment> {
        let mut released = Vec::new();
        while self.windows.front().is_some_and(|window| window.settled) {
            if let Some(window) = self.windows.pop_front() {
                released.extend(window.segment(self.source, &mut self.ids));
            }
        }
        released
    }
}

#[derive(Debug)]
pub(crate) struct StreamEnd {
    pub(crate) lost_text: bool,
    pub(crate) segments: Vec<Segment>,
}
