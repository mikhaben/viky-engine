use std::time::Instant;

use viky_core::{
    Capabilities, ChunkStats, Effect, HostTime, Input, InputKind, OperationId, Session,
    SessionPolicy, SttMode, TranscriptState, TurnId,
};

use super::{EventTap, FINAL, Observation, Outcome, PARTIALS, TURN, localized, require};

pub(super) struct StreamingHost {
    session: Session,
    started: Instant,
    capture: Option<OperationId>,
    recognizer: Option<OperationId>,
    finalizing: Option<OperationId>,
    take: Vec<f32>,
    recognized: Vec<f32>,
    retained: Option<(TurnId, Vec<f32>)>,
    ended: bool,
    pub(super) tap: EventTap,
}

impl StreamingHost {
    pub(super) fn new(policy: SessionPolicy) -> Outcome<Self> {
        let capabilities = Capabilities {
            audio_input: true,
            stt: Some(SttMode::Streaming),
            ..Capabilities::default()
        };
        Ok(Self {
            session: Session::new(capabilities, policy)
                .map_err(|_| "streaming host rejected fixture policy")?,
            started: Instant::now(),
            capture: None,
            recognizer: None,
            finalizing: None,
            take: Vec::new(),
            recognized: Vec::new(),
            retained: None,
            ended: false,
            tap: EventTap::default(),
        })
    }

    pub(super) fn capture(&mut self, samples: &[f32]) -> Outcome<()> {
        let capture = self.capture.ok_or("fixture has no open capture")?;
        let first = self.recognized.is_empty();
        self.send(
            InputKind::Audio {
                capture,
                stats: ChunkStats::measure(samples),
            },
            samples,
        )?;
        if first && !self.recognized.is_empty() {
            let stt = self
                .recognizer
                .ok_or("fixture has no open recognition stream")?;
            for (text, state) in PARTIALS {
                self.send(
                    InputKind::SttResult {
                        stt,
                        transcript: localized(text, state),
                    },
                    &[],
                )?;
            }
        }
        Ok(())
    }

    pub(super) fn finalizing(&self) -> Outcome<OperationId> {
        self.finalizing
            .ok_or_else(|| "release did not request streaming finalization".into())
    }

    pub(super) fn finish(&mut self, stt: OperationId) -> Outcome<()> {
        self.send(
            InputKind::SttResult {
                stt,
                transcript: localized(FINAL, TranscriptState::Final),
            },
            &[],
        )?;
        self.send(InputKind::SttEnded { stt }, &[])?;
        if self.recognizer == Some(stt) {
            self.recognizer = None;
        }
        Ok(())
    }

    pub(super) fn send(&mut self, kind: InputKind, samples: &[f32]) -> Outcome<()> {
        let at = HostTime {
            nanoseconds: u64::try_from(self.started.elapsed().as_nanos())?,
        };
        let effects = self
            .session
            .step(Input { at, kind })
            .map_err(|_| "streaming host rejected fixture input")?;
        for effect in effects {
            match effect {
                Effect::Emit(event) => self.tap.observe(event, Some(EventTap::deliver)),
                Effect::ResetTake => {
                    self.take.clear();
                    self.recognized.clear();
                    self.retained = None;
                }
                Effect::AdmitAudio { to_take, to_stt } => {
                    if to_take {
                        self.take.extend_from_slice(samples);
                    }
                    if to_stt {
                        require(
                            self.recognizer.is_some(),
                            "audio admitted without open recognition",
                        )?;
                        self.recognized.extend_from_slice(samples);
                    }
                }
                Effect::RetainTake { turn } => {
                    self.retained = Some((turn, std::mem::take(&mut self.take)));
                }
                Effect::DiscardTake => self.take.clear(),
                Effect::StartCapture { capture } => {
                    require(self.capture.is_none(), "host opened overlapping capture")?;
                    self.capture = Some(capture);
                }
                Effect::StopCapture { capture } => {
                    require(
                        self.capture == Some(capture),
                        "host stopped the wrong capture",
                    )?;
                    self.capture = None;
                }
                Effect::BeginStreamingStt { stt } => {
                    require(
                        self.recognizer.is_none(),
                        "host opened overlapping recognition",
                    )?;
                    self.recognizer = Some(stt);
                }
                Effect::FinalizeStt { stt } => {
                    require(
                        self.recognizer == Some(stt) && self.finalizing.is_none(),
                        "host finalized the wrong recognition",
                    )?;
                    self.finalizing = Some(stt);
                }
                Effect::CancelStt { stt } => {
                    require(
                        self.recognizer == Some(stt),
                        "host cancelled the wrong recognition",
                    )?;
                    self.recognizer = None;
                }
                Effect::ReleaseModules => require(
                    self.capture.is_none() && self.recognizer.is_none(),
                    "host released modules with live work",
                )?,
                Effect::FinishEvents => self.ended = true,
                Effect::StartTimer { .. }
                | Effect::CancelTimer { .. }
                | Effect::UseAudioInput
                | Effect::UseSpeech
                | Effect::BeginBatchStt { .. } => {
                    return Err("unexpected host effect in streaming comparison".into());
                }
            }
        }
        Ok(())
    }

    pub(super) fn observation(
        self,
        terminals_before_shutdown: usize,
        idle_before_shutdown: bool,
        released: Instant,
        cancelled: Option<Instant>,
    ) -> Outcome<Observation> {
        require(
            self.ended && self.capture.is_none() && self.recognizer.is_none(),
            "streaming host did not shut down",
        )?;
        let retained = self
            .retained
            .filter(|(turn, _)| *turn == TURN)
            .map(|(_, samples)| samples);
        Ok(Observation {
            tap: self.tap,
            terminals_before_shutdown,
            idle_before_shutdown,
            retained,
            recognized: Some(self.recognized),
            released,
            cancelled,
        })
    }
}
