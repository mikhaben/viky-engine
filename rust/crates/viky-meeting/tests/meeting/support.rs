use std::collections::{BTreeMap, BTreeSet};

use viky_meeting::{
    ArchiveSummary, Call, Completion, DeviceSelection, Effect, Epoch, Event, Failure,
    FailureModule, Input, LabelRequest, LaneConfig, MeetingConfig, MeetingResult, MeetingSession,
    MeetingState, OperationId, ReplayRequest, Request, Segment, SegmentId, Source, SpeakerId,
    StartRequest, TextState, TimerId, WindowIndex,
};

pub(crate) const ORIGIN: f64 = 10.0;
pub(crate) const SECOND: usize = 16_000;
pub(crate) const WINDOW: u64 = 480_000;
pub(crate) use viky_meeting::Source::{Microphone, System};

const LANE: LaneConfig = LaneConfig {
    streaming: true,
    window_seconds: 30.0,
};

pub(crate) fn live() -> MeetingConfig {
    MeetingConfig {
        system: LANE,
        microphone: Some(LANE),
        labels_speakers: false,
        finalization_deadline_seconds: Some(5.0),
    }
}

pub(crate) fn deferred() -> MeetingConfig {
    let lane = LaneConfig {
        streaming: false,
        ..LANE
    };
    MeetingConfig {
        system: lane,
        microphone: Some(lane),
        ..live()
    }
}

pub(crate) fn start_request() -> StartRequest {
    StartRequest {
        id_seed: [7; 16],
        archives_audio: true,
        microphone_device: DeviceSelection::SystemDefault,
        known_speakers: Vec::new(),
    }
}

pub(crate) struct Meeting {
    session: MeetingSession,
    pub(crate) epoch: Epoch,
    pub(crate) now: f64,
}

impl Meeting {
    #[expect(
        clippy::unwrap_used,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub(crate) fn new(config: MeetingConfig) -> Self {
        Self {
            session: MeetingSession::new(config).unwrap(),
            epoch: Epoch(0),
            now: ORIGIN,
        }
    }

    pub(crate) fn recording(config: MeetingConfig) -> Self {
        let prepares_first = config.system.streaming;
        let mut meeting = Self::new(config);
        meeting.start(start_request());
        if prepares_first {
            meeting.prepare(System);
            meeting.prepare(Microphone);
        }
        meeting.open_capture(System);
        meeting.open_capture(Microphone);
        meeting
    }

    pub(crate) fn try_send(&mut self, input: Input) -> Result<Vec<Effect>, Failure> {
        self.session.step(self.now, input)
    }

    #[expect(
        clippy::unwrap_used,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub(crate) fn send(&mut self, input: Input) -> Vec<Effect> {
        self.try_send(input).unwrap()
    }

    pub(crate) fn complete(&mut self, completion: Completion) -> Vec<Effect> {
        let epoch = self.epoch;
        self.send(Input::Completion { epoch, completion })
    }

    pub(crate) fn start(&mut self, request: StartRequest) -> Vec<Effect> {
        self.epoch = Epoch(self.epoch.0 + 1);
        self.send(Input::Start(request))
    }

    pub(crate) fn replay(&mut self, sources: &[Source]) -> Vec<Effect> {
        self.epoch = Epoch(self.epoch.0 + 1);
        self.send(Input::Replay(ReplayRequest {
            id_seed: [7; 16],
            sources: BTreeSet::from_iter(sources.iter().copied()),
        }))
    }

    pub(crate) fn prepare(&mut self, source: Source) -> Vec<Effect> {
        self.complete(Completion::RecognizerPrepared {
            source,
            result: Ok(()),
        })
    }

    pub(crate) fn open_capture(&mut self, source: Source) -> Vec<Effect> {
        self.complete(Completion::CaptureStarted {
            source,
            result: Ok(()),
        })
    }

    pub(crate) fn capture(
        &mut self,
        source: Source,
        host_seconds: f64,
        count: usize,
        value: f32,
    ) -> Vec<Effect> {
        let end_seconds = host_seconds + count as f64 / 16_000.0;
        self.now = self.now.max(end_seconds);
        self.complete(Completion::Captured {
            source,
            start_seconds: host_seconds,
            end_seconds,
            samples: vec![value; count].into(),
        })
    }

    pub(crate) fn recognize(
        &mut self,
        source: Source,
        window: u64,
        text: &str,
        state: TextState,
    ) -> Vec<Effect> {
        self.complete(Completion::Recognized {
            source,
            window: WindowIndex(window),
            text: text.to_owned(),
            state,
        })
    }

    pub(crate) fn end_recognition(
        &mut self,
        source: Source,
        window: u64,
        failure: Option<Failure>,
    ) -> Vec<Effect> {
        self.complete(Completion::RecognitionEnded {
            source,
            window: WindowIndex(window),
            failure,
        })
    }

    pub(crate) fn finish_window(&mut self, source: Source, window: u64, text: &str) -> Vec<Effect> {
        let mut effects = self.recognize(source, window, text, TextState::Final);
        effects.extend(self.end_recognition(source, window, None));
        effects
    }

    pub(crate) fn close_captures(&mut self) -> Vec<Effect> {
        let mut effects = self.complete(Completion::CaptureStopped { source: System });
        effects.extend(self.complete(Completion::CaptureStopped { source: Microphone }));
        effects
    }

    pub(crate) fn close_archive(&mut self, system: u64, microphone: u64) -> Vec<Effect> {
        self.complete(Completion::ArchiveClosed(ArchiveSummary {
            frame_counts: BTreeMap::from([(System, system), (Microphone, microphone)]),
            failures: BTreeMap::new(),
        }))
    }

    pub(crate) fn inspect(&mut self, source: Source, samples: u64) -> Vec<Effect> {
        self.complete(Completion::ArchiveInspected {
            source,
            result: Ok(samples),
        })
    }

    pub(crate) fn read(&mut self, source: Source, start_sample: u64, count: usize) -> Vec<Effect> {
        self.complete(Completion::ArchiveRead {
            source,
            start_sample,
            result: Ok(vec![0.5; count].into()),
        })
    }
}

pub(crate) fn requests(effects: &[Effect]) -> Vec<Request> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::Request { request, .. } => Some(request.clone()),
            _ => None,
        })
        .collect()
}

pub(crate) fn events(effects: &[Effect]) -> Vec<Event> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::Emit(event) => Some(event.clone()),
            _ => None,
        })
        .collect()
}

pub(crate) fn states(effects: &[Effect]) -> Vec<MeetingState> {
    events(effects)
        .into_iter()
        .filter_map(|event| match event {
            Event::StateChanged(state) => Some(state),
            _ => None,
        })
        .collect()
}

pub(crate) fn failure_codes(effects: &[Effect]) -> Vec<(Source, String)> {
    events(effects)
        .into_iter()
        .filter_map(|event| match event {
            Event::SourceFailed(source, failure) => Some((source, failure.code.into_owned())),
            _ => None,
        })
        .collect()
}

pub(crate) fn released(effects: &[Effect]) -> Vec<(Source, f64, f64, String)> {
    events(effects)
        .into_iter()
        .filter_map(|event| match event {
            Event::TranscriptSegment(segment) => Some(summary(&segment)),
            _ => None,
        })
        .collect()
}

pub(crate) fn summary(segment: &Segment) -> (Source, f64, f64, String) {
    (
        segment.source(),
        segment.start_seconds(),
        segment.end_seconds(),
        segment.text().to_owned(),
    )
}

pub(crate) fn returned(effects: &[Effect]) -> Option<(Call, Result<(), String>)> {
    effects.iter().find_map(|effect| match effect {
        Effect::Returned { call, result } => Some((
            *call,
            result.clone().map_err(|failure| failure.code.into_owned()),
        )),
        _ => None,
    })
}

pub(crate) fn settled(effects: &[Effect]) -> Option<MeetingResult> {
    effects.iter().find_map(|effect| match effect {
        Effect::Settled(result) => Some((**result).clone()),
        _ => None,
    })
}

pub(crate) fn timer(effects: &[Effect]) -> TimerId {
    requests(effects)
        .into_iter()
        .find_map(|request| match request {
            Request::StartTimer { timer, .. } => Some(timer),
            _ => None,
        })
        .expect("the step arms a deadline")
}

pub(crate) fn label_operation(effects: &[Effect]) -> OperationId {
    requests(effects)
        .into_iter()
        .find_map(|request| match request {
            Request::Label { request, .. } => Some(match request {
                LabelRequest::Diarize { operation, .. }
                | LabelRequest::FinishDiarizer { operation }
                | LabelRequest::Embed { operation, .. }
                | LabelRequest::DecodeTurn { operation, .. } => operation,
            }),
            _ => None,
        })
        .expect("the step asks for a labelling operation")
}

pub(crate) fn provider_failure(code: &'static str) -> Failure {
    Failure::new(FailureModule::Stt, code, "synthetic provider failure")
}

#[expect(
    clippy::unwrap_used,
    reason = "frozen when this crate joined the workspace lints"
)]
pub(crate) fn segment(
    id: u8,
    source: Source,
    start_seconds: f64,
    end_seconds: f64,
    text: &str,
    speaker: Option<&str>,
) -> Segment {
    Segment::new(
        SegmentId::from_bytes([id; 16]),
        source,
        start_seconds,
        end_seconds,
        text,
        speaker.map(SpeakerId::new),
    )
    .unwrap()
}
