use std::num::{NonZeroU32, NonZeroUsize};

use crate::budget::SampleBudget;
use crate::clock::first_whole_sample_after;
use crate::failure::AudioFailure;
use crate::intake::{Admitted, Clip, Gap, Segment};
use crate::lease::Lease;
use crate::pre_roll::PreRoll;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ActivationPolicy {
    pub speech_threshold_dbfs: f32,
    pub window_samples: NonZeroU32,
    pub attack_samples: u64,
    pub hangover_samples: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActivationPhase {
    Disarmed,
    Armed,
    Capturing,
    Draining,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EndCause {
    Silence,
    Stopped,
    Disarmed,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ActivationEvent {
    Level {
        at_sample: i64,
        dbfs: f32,
    },
    Started {
        at_sample: i64,
        pre_roll: Option<Clip>,
    },
    Audio(Clip),
    Ended {
        at_sample: i64,
        cause: EndCause,
    },
}

#[derive(Debug, Clone, Copy)]
enum State {
    Disarmed,
    Armed {
        lease: Lease,
    },
    Capturing {
        lease: Lease,
        captured_to: i64,
        quiet_samples: u64,
        awaiting_speech: bool,
    },
    Draining {
        lease: Lease,
        rearm: bool,
    },
}

#[derive(Debug, Default)]
struct Window {
    sum_of_squares: f64,
    samples: usize,
}

impl Window {
    fn add(&mut self, samples: &[f32]) {
        self.sum_of_squares += samples
            .iter()
            .map(|sample| f64::from(*sample) * f64::from(*sample))
            .sum::<f64>();
        self.samples += samples.len();
    }

    fn take_dbfs(&mut self) -> f32 {
        let window = std::mem::take(self);
        let mean_square = window.sum_of_squares / window.samples as f64;
        (10.0 * mean_square.log10()) as f32
    }
}

#[derive(Debug)]
pub struct Activator {
    policy: ActivationPolicy,
    state: State,
    window: Window,
    loud_samples: u64,
    armed_at_ns: Option<u64>,
    pre_roll: Option<PreRoll>,
}

impl Activator {
    pub fn new(policy: ActivationPolicy) -> Result<Self, AudioFailure> {
        if !policy.speech_threshold_dbfs.is_finite() {
            return Err(AudioFailure::InvalidSpeechThreshold {
                dbfs: policy.speech_threshold_dbfs,
            });
        }
        Ok(Self {
            policy,
            state: State::Disarmed,
            window: Window::default(),
            loud_samples: 0,
            armed_at_ns: None,
            pre_roll: None,
        })
    }

    pub fn with_pre_roll(
        policy: ActivationPolicy,
        samples: NonZeroUsize,
        budget: &SampleBudget,
    ) -> Result<Self, AudioFailure> {
        let mut activator = Self::new(policy)?;
        activator.pre_roll = Some(PreRoll::new(samples, budget)?);
        Ok(activator)
    }

    pub fn phase(&self) -> ActivationPhase {
        match self.state {
            State::Disarmed => ActivationPhase::Disarmed,
            State::Armed { .. } => ActivationPhase::Armed,
            State::Capturing { .. } => ActivationPhase::Capturing,
            State::Draining { .. } => ActivationPhase::Draining,
        }
    }

    pub fn arm(&mut self, lease: Lease, at_ns: u64) -> Result<(), AudioFailure> {
        if !matches!(self.state, State::Disarmed) {
            return Err(AudioFailure::ActivationInUse {
                phase: self.phase(),
            });
        }
        self.forget_heard_audio();
        self.armed_at_ns = Some(at_ns);
        self.state = State::Armed { lease };
        Ok(())
    }

    pub fn follow(&mut self, from: Lease, to: Lease) -> Result<(), AudioFailure> {
        let held = match &mut self.state {
            State::Disarmed => return Ok(()),
            State::Armed { lease }
            | State::Capturing { lease, .. }
            | State::Draining { lease, .. } => lease,
        };
        if *held != from {
            return Err(AudioFailure::StaleLease);
        }
        *held = to;
        self.forget_heard_audio();
        Ok(())
    }

    pub fn feed(&mut self, admitted: &Admitted<'_>) -> Result<Vec<ActivationEvent>, AudioFailure> {
        let lease = match self.state {
            State::Disarmed | State::Draining { rearm: false, .. } => return Ok(Vec::new()),
            State::Armed { lease }
            | State::Capturing { lease, .. }
            | State::Draining { lease, rearm: true } => lease,
        };
        if lease != admitted.lease() {
            return Err(AudioFailure::StaleLease);
        }
        let mut events = Vec::new();
        for (segment, samples) in admitted.audio() {
            if let Some(gap) = segment.gap {
                self.interrupt(gap);
            }
            if let Some(from) = self.first_sample_after_arming(segment, samples.len()) {
                self.hear(segment, samples, from, &mut events);
            }
        }
        Ok(events)
    }

    pub fn stop(&mut self) -> Option<ActivationEvent> {
        self.end_capture(EndCause::Stopped, true)
    }

    pub fn disarm(&mut self) -> Option<ActivationEvent> {
        let ended = self.end_capture(EndCause::Disarmed, false);
        self.forget_heard_audio();
        self.state = match self.state {
            State::Draining { lease, .. } => State::Draining {
                lease,
                rearm: false,
            },
            State::Disarmed | State::Armed { .. } | State::Capturing { .. } => State::Disarmed,
        };
        ended
    }

    pub fn drained(&mut self) -> ActivationPhase {
        if let State::Draining { lease, rearm } = self.state {
            self.state = if rearm {
                State::Armed { lease }
            } else {
                State::Disarmed
            };
        }
        self.phase()
    }

    pub fn clear_pre_roll(&mut self) {
        if let Some(pre_roll) = &mut self.pre_roll {
            pre_roll.clear();
        }
    }

    fn hear(
        &mut self,
        segment: &Segment,
        samples: &[f32],
        from: usize,
        events: &mut Vec<ActivationEvent>,
    ) {
        let window_samples = self.policy.window_samples.get() as usize;
        let mut cursor = from;
        let mut captured_from = matches!(self.state, State::Capturing { .. }).then_some(from);
        while cursor < samples.len() {
            let wanted = window_samples - self.window.samples;
            let end = samples.len().min(cursor + wanted);
            let piece = &samples[cursor..end];
            cursor = end;
            let at_sample = segment.start_sample + cursor as i64;
            self.window.add(piece);
            match &mut self.state {
                State::Capturing { captured_to, .. } => *captured_to = at_sample,
                State::Armed { .. } | State::Draining { .. } | State::Disarmed => {
                    if let Some(pre_roll) = &mut self.pre_roll {
                        pre_roll.push(piece, at_sample);
                    }
                }
            }
            if self.window.samples < window_samples {
                break;
            }
            let dbfs = self.window.take_dbfs();
            events.push(ActivationEvent::Level { at_sample, dbfs });
            let loud = dbfs >= self.policy.speech_threshold_dbfs;
            if self.starts_capture(loud, at_sample) {
                events.push(ActivationEvent::Started {
                    at_sample,
                    pre_roll: self.pre_roll.as_mut().and_then(PreRoll::take),
                });
                captured_from = Some(cursor);
            } else if self.falls_silent(loud) {
                if let Some(start) = captured_from.take() {
                    events.push(captured(segment, samples, start, cursor));
                }
                events.extend(self.end_capture(EndCause::Silence, true));
            }
        }
        if let Some(start) = captured_from
            && start < cursor
        {
            events.push(captured(segment, samples, start, cursor));
        }
    }

    fn starts_capture(&mut self, loud: bool, at_sample: i64) -> bool {
        let lease = match self.state {
            State::Armed { lease } => Some(lease),
            State::Draining { .. } => None,
            State::Disarmed | State::Capturing { .. } => return false,
        };
        self.loud_samples = if loud {
            self.loud_samples + u64::from(self.policy.window_samples.get())
        } else {
            0
        };
        let Some(lease) = lease else { return false };
        if !loud || self.loud_samples < self.policy.attack_samples {
            return false;
        }
        self.loud_samples = 0;
        self.state = State::Capturing {
            lease,
            captured_to: at_sample,
            quiet_samples: 0,
            awaiting_speech: false,
        };
        true
    }

    fn falls_silent(&mut self, loud: bool) -> bool {
        let State::Capturing {
            quiet_samples,
            awaiting_speech,
            ..
        } = &mut self.state
        else {
            return false;
        };
        if loud {
            *quiet_samples = 0;
            *awaiting_speech = false;
            return false;
        }
        if *awaiting_speech {
            return false;
        }
        *quiet_samples += u64::from(self.policy.window_samples.get());
        *quiet_samples >= self.policy.hangover_samples
    }

    fn end_capture(&mut self, cause: EndCause, rearm: bool) -> Option<ActivationEvent> {
        let State::Capturing {
            lease, captured_to, ..
        } = self.state
        else {
            return None;
        };
        self.forget_heard_audio();
        self.state = State::Draining { lease, rearm };
        Some(ActivationEvent::Ended {
            at_sample: captured_to,
            cause,
        })
    }

    fn interrupt(&mut self, gap: Gap) {
        self.forget_heard_audio();
        if let State::Capturing {
            quiet_samples,
            awaiting_speech,
            ..
        } = &mut self.state
        {
            *quiet_samples = 0;
            *awaiting_speech |= gap.paused;
        }
    }

    fn forget_heard_audio(&mut self) {
        self.window = Window::default();
        self.loud_samples = 0;
        self.clear_pre_roll();
    }

    fn first_sample_after_arming(&mut self, segment: &Segment, count: usize) -> Option<usize> {
        let Some(armed_at_ns) = self.armed_at_ns else {
            return Some(0);
        };
        let from = first_whole_sample_after(segment.captured_at_ns?, armed_at_ns, count);
        if from == count {
            return None;
        }
        self.armed_at_ns = None;
        Some(from)
    }
}

fn captured(segment: &Segment, samples: &[f32], start: usize, end: usize) -> ActivationEvent {
    ActivationEvent::Audio(Clip {
        start_sample: segment.start_sample + start as i64,
        samples: samples[start..end].to_vec(),
        gap: segment.gap.filter(|_| start == 0),
    })
}
