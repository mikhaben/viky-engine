use std::collections::BTreeMap;
use std::mem;

use crate::failure::{Failure, FailureModule, code, lane_failure};
use crate::protocol::{
    ArchiveSummary, Call, Completion, DeviceSelection, Effect, Epoch, Event, LaneConfig,
    MeetingConfig, MeetingResult, MeetingState, ReplayRequest, Request, SourceState, StartRequest,
    TimerId,
};
use crate::segment::{IdSource, LabelledWindow, Segment, Source, SpeakerProfile, WindowIndex};

mod archive_decode;
mod lane;
mod live;

use archive_decode::ArchiveDecode;
use lane::{Capture, Labelling, Lane};

pub(crate) const LANE_ORDER: [Source; 2] = [Source::System, Source::Microphone];

#[derive(Debug)]
pub(crate) enum Plan {
    Live(StartRequest),
    Replay(ReplayRequest),
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Phase {
    Preparing,
    OpeningSystem,
    OpeningMicrophone,
    Recording,
    StoppingCapture,
    ClosingForDecode,
    DecodingArchive,
    SettlingRecognition,
    SettlingLabels,
    ClosingArchive,
    Abandoning(MeetingState),
    Settled,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Archive {
    Off,
    Open,
    Closing,
    Closed,
}

#[derive(Debug)]
pub(crate) struct Take {
    pub(crate) now_seconds: f64,
    epoch: Epoch,
    started_at: f64,
    is_replay: bool,
    is_streaming: bool,
    labels_speakers: bool,
    deadline_seconds: Option<f64>,
    phase: Phase,
    pending_call: Option<Call>,
    call_failure: Option<Failure>,
    lanes: [Lane; 2],
    ids: IdSource,
    archive: Archive,
    counts_frames: bool,
    microphone_device: DeviceSelection,
    known_speakers: Vec<SpeakerProfile>,
    decode: Option<ArchiveDecode>,
    deadline: Option<TimerId>,
    last_timer: u64,
    captured_seconds: f64,
    duration_seconds: Option<f64>,
    segments: Vec<Segment>,
    labelled_windows: Vec<LabelledWindow>,
    speakers: Vec<SpeakerProfile>,
    effects: Vec<Effect>,
    result: Option<MeetingResult>,
}

impl Take {
    pub(crate) fn new(config: &MeetingConfig, epoch: Epoch, now_seconds: f64, plan: &Plan) -> Self {
        let (call, id_seed) = match plan {
            Plan::Live(request) => (Call::Start, request.id_seed),
            Plan::Replay(request) => (Call::Replay, request.id_seed),
        };
        let mut ids = IdSource::new(id_seed);
        let system = Lane::new(Source::System, Some(config.system), now_seconds, ids.fork());
        let microphone = Lane::new(
            Source::Microphone,
            config.microphone,
            now_seconds,
            ids.fork(),
        );
        Self {
            now_seconds,
            epoch,
            started_at: now_seconds,
            is_replay: call == Call::Replay,
            is_streaming: config.system.streaming,
            labels_speakers: config.labels_speakers,
            deadline_seconds: config.finalization_deadline_seconds,
            phase: Phase::Preparing,
            pending_call: Some(call),
            call_failure: None,
            lanes: [system, microphone],
            ids,
            archive: Archive::Off,
            counts_frames: false,
            microphone_device: DeviceSelection::SystemDefault,
            known_speakers: Vec::new(),
            decode: None,
            deadline: None,
            last_timer: 0,
            captured_seconds: 0.0,
            duration_seconds: None,
            segments: Vec::new(),
            labelled_windows: Vec::new(),
            speakers: Vec::new(),
            effects: Vec::new(),
            result: None,
        }
    }

    pub(crate) fn begin(&mut self, plan: Plan, microphone: Option<LaneConfig>) {
        self.emit(Event::StateChanged(MeetingState::Preparing));
        match plan {
            Plan::Live(request) => self.begin_live(request, microphone),
            Plan::Replay(request) => self.begin_replay(&request),
        }
        self.advance();
    }

    pub(crate) fn pending_call(&self) -> Option<Call> {
        self.pending_call
    }

    pub(crate) fn duration_seconds(&self) -> f64 {
        self.duration_seconds
            .unwrap_or_else(|| self.elapsed_seconds())
    }

    pub(crate) fn has_requested_capture(&self, source: Source) -> bool {
        self.lanes
            .iter()
            .any(|lane| lane.source == source && lane.capture != Capture::Unopened)
    }

    pub(crate) fn take_effects(&mut self) -> Vec<Effect> {
        mem::take(&mut self.effects)
    }

    pub(crate) fn take_result(&mut self) -> Option<MeetingResult> {
        self.result.take()
    }

    pub(crate) fn stop(&mut self) {
        if self.is_replay {
            self.abandon(MeetingState::Cancelled);
        } else {
            self.stop_recording();
        }
        self.advance();
    }

    pub(crate) fn cancel(&mut self) {
        self.interrupt_start();
        self.abandon(MeetingState::Cancelled);
        self.advance();
    }

    pub(crate) fn stop_archiving(&mut self) {
        if self.is_abandoned_or_closing() {
            return;
        }
        self.counts_frames = false;
        if self.archive != Archive::Open {
            return;
        }
        if self.is_streaming {
            self.close_archive();
        } else {
            self.lane(Source::System).failures.record(&Failure::new(
                FailureModule::AudioInput,
                code::DEFERRED_ARCHIVE_STOPPED,
                "After-Stop capture stopped because audio retention reached the critical disk policy",
            ));
            self.stop_recording();
        }
        self.advance();
    }

    pub(crate) fn complete(&mut self, completion: Completion) {
        match completion {
            Completion::RecognizerPrepared { source, result } => self.prepared(source, result),
            Completion::CaptureStarted { source, result } => self.capture_started(source, result),
            Completion::Captured {
                source,
                start_seconds,
                end_seconds,
                samples,
            } => self.captured(source, start_seconds, end_seconds, samples),
            Completion::CaptureEnded { source, failure } => self.capture_ended(source, failure),
            Completion::CaptureStopped { source } => {
                let lane = self.lane(source);
                if lane.capture == Capture::Closing {
                    lane.capture = Capture::Closed;
                    lane.delivers_audio = false;
                }
            }
            Completion::ArchiveAppended { source, result } => self.archive_appended(source, result),
            Completion::ArchiveClosed(summary) => self.archive_closed(summary),
            Completion::DiarizerOpened { source, result } => self.diarizer_opened(source, result),
            Completion::Labelled {
                source,
                operation,
                result,
            } => {
                if self.accepts_text()
                    && let Some(Labelling::Running(labeller)) = &mut self.lane(source).labelling
                {
                    let outputs = labeller.complete(operation, result);
                    self.apply_labels(source, outputs);
                }
            }
            Completion::RecognitionConsumed {
                source,
                window,
                samples,
            } => self.lane(source).recognition.consumed(window, samples),
            Completion::Recognized {
                source,
                window,
                text,
                state,
            } => {
                if self.accepts_text() {
                    match self.lane(source).recognition.accept(window, &text, state) {
                        Ok(recognized) => {
                            if let Some(preview) = recognized.preview {
                                self.emit(Event::TranscriptPreview(source, preview));
                            }
                            self.release(recognized.segments);
                        }
                        Err(failure) if self.decode.is_some() => {
                            self.fail_decoding(source, &failure);
                        }
                        Err(failure) => self.fail_lane(source, &failure),
                    }
                }
            }
            Completion::RecognitionEnded {
                source,
                window,
                failure,
            } => self.recognition_ended(source, window, failure),
            Completion::ArchiveInspected { source, result } => {
                self.archive_inspected(source, result);
            }
            Completion::ArchiveRead {
                source,
                start_sample,
                result,
            } => self.archive_read(source, start_sample, result),
            Completion::TimerFired(timer) => {
                if self.deadline == Some(timer) {
                    self.deadline = None;
                    self.deadline_passed();
                }
            }
        }
        self.advance();
    }

    fn begin_live(&mut self, request: StartRequest, microphone: Option<LaneConfig>) {
        if microphone.is_some_and(|lane| lane.streaming != self.is_streaming) {
            self.fail_call(Failure::new(
                FailureModule::Session,
                code::MIXED_MODES,
                "meeting lanes must share live or after-Stop transcription mode",
            ));
            return;
        }
        if !self.is_streaming && !request.archives_audio {
            self.fail_call(Failure::new(
                FailureModule::Session,
                code::DEFERRED_NEEDS_ARCHIVE,
                "After-Stop transcription requires retained audio; recording cannot start without archiving",
            ));
            return;
        }
        self.archive = if request.archives_audio {
            Archive::Open
        } else {
            Archive::Off
        };
        self.counts_frames = !request.archives_audio;
        self.microphone_device = request.microphone_device;
        self.known_speakers = request.known_speakers;
        if self.is_streaming {
            for source in self.configured_sources() {
                self.request(Request::PrepareRecognizer { source });
            }
        } else {
            self.open_capture();
        }
    }

    fn prepared(&mut self, source: Source, result: Result<(), Failure>) {
        if self.phase == Phase::DecodingArchive {
            self.decoder_prepared(source, result);
            return;
        }
        if self.phase != Phase::Preparing {
            return;
        }
        match result {
            Ok(()) => {
                self.lane(source).is_prepared = true;
                let all_prepared = self
                    .lanes
                    .iter()
                    .all(|lane| lane.is_prepared || !lane.is_configured);
                if all_prepared {
                    self.open_capture();
                }
            }
            Err(failure) => self.fail_call(failure),
        }
    }

    fn open_capture(&mut self) {
        if self.archive == Archive::Open {
            self.request(Request::OpenArchive);
        }
        if self.is_streaming {
            for source in self.configured_sources() {
                if self.labels_speakers {
                    self.open_labeller(source);
                }
                self.open_window(source, WindowIndex(0));
            }
        }
        self.phase = Phase::OpeningSystem;
        self.lane(Source::System).capture = Capture::Opening;
        self.request(Request::StartSystemCapture);
    }

    fn capture_started(&mut self, source: Source, result: Result<(), Failure>) {
        let lane = self.lane(source);
        if lane.capture != Capture::Opening {
            if result.is_ok() {
                self.request(Request::StopCapture { source });
            }
            return;
        }
        lane.capture = Capture::Open;
        match result {
            Ok(()) => {
                lane.delivers_audio = true;
                self.emit_source_state(source, SourceState::WaitingForSignal);
            }
            Err(failure) if source == Source::System => {
                self.fail_call(failure);
                return;
            }
            Err(failure) => self.fail_lane(source, &failure),
        }
        if source == Source::System && self.lane(Source::Microphone).is_configured {
            self.phase = Phase::OpeningMicrophone;
            self.lane(Source::Microphone).capture = Capture::Opening;
            let device = self.microphone_device.clone();
            self.request(Request::StartMicrophoneCapture { device });
        } else {
            self.finish_start();
        }
    }

    fn finish_start(&mut self) {
        self.phase = Phase::Recording;
        let records = self.lanes.iter().any(|lane| lane.delivers_audio);
        if records {
            self.emit(Event::StateChanged(MeetingState::Recording));
        }
        self.return_call(Ok(()));
        if !records {
            self.stop_recording();
        }
    }

    fn archive_appended(&mut self, source: Source, result: Result<(), Failure>) {
        if self.is_abandoned() {
            return;
        }
        match result {
            Ok(()) => {
                let lane = self.lane(source);
                lane.archive_has_frames = Some(true);
                lane.refuses_archive = false;
            }
            Err(failure) => {
                self.lane(source).refuses_archive = true;
                self.fail_lane(source, &failure);
                if !self.is_streaming {
                    self.stop_recording();
                }
            }
        }
    }

    fn archive_closed(&mut self, summary: ArchiveSummary) {
        if self.archive != Archive::Closing {
            return;
        }
        self.archive = Archive::Closed;
        for (source, frames) in summary.frame_counts {
            self.lane(source).archive_has_frames = Some(frames > 0);
        }
        for (source, failure) in summary.failures {
            self.note_failure(source, &failure);
        }
    }

    fn capture_ended(&mut self, source: Source, failure: Option<Failure>) {
        let is_opening_or_recording =
            matches!(self.phase, Phase::OpeningMicrophone | Phase::Recording);
        let failure = match failure {
            Some(failure) => failure,
            None if is_opening_or_recording => {
                let code = match source {
                    Source::System => code::SYSTEM_ENDED,
                    Source::Microphone => code::MICROPHONE_ENDED,
                };
                Failure::new(
                    FailureModule::AudioInput,
                    code,
                    format!("{source} capture stream ended before intentional stop"),
                )
            }
            None => return,
        };
        if is_opening_or_recording || self.phase == Phase::StoppingCapture {
            self.lose_capture(source, &failure);
        }
    }

    fn lose_capture(&mut self, source: Source, failure: &Failure) {
        if !mem::take(&mut self.lane(source).delivers_audio) {
            return;
        }
        self.fail_lane(source, failure);
        if self.phase == Phase::Recording && !self.lanes.iter().any(|lane| lane.delivers_audio) {
            self.stop_recording();
        }
    }

    fn stop_recording(&mut self) {
        if !matches!(
            self.phase,
            Phase::Preparing | Phase::OpeningSystem | Phase::OpeningMicrophone | Phase::Recording
        ) {
            return;
        }
        self.interrupt_start();
        self.emit(Event::StateChanged(MeetingState::Stopping));
        if self.phase == Phase::Preparing {
            self.archive = Archive::Off;
        }
        self.close_captures();
        self.phase = Phase::StoppingCapture;
    }

    fn finish_capture(&mut self) {
        self.duration_seconds = Some(self.captured_seconds.max(self.elapsed_seconds()));
        for source in LANE_ORDER {
            self.finish_feeding(source);
            if let Some(Labelling::Running(labeller)) = &mut self.lane(source).labelling {
                let outputs = labeller.end_input();
                self.apply_labels(source, outputs);
            }
        }
        self.emit(Event::StateChanged(MeetingState::Transcribing));
        if self.is_streaming {
            self.phase = Phase::SettlingRecognition;
            if self.has_open_recognition() {
                self.arm_deadline();
            }
        } else {
            self.close_archive();
            self.phase = Phase::ClosingForDecode;
        }
    }

    fn settle_labels(&mut self) {
        self.disarm_deadline();
        self.phase = Phase::SettlingLabels;
        if self.lanes.iter().any(Lane::labels_are_running) {
            self.arm_deadline();
        }
    }

    fn close_after_labels(&mut self) {
        self.disarm_deadline();
        self.close_archive();
        self.phase = Phase::ClosingArchive;
    }

    fn finish_take(&mut self) {
        if !self.is_replay {
            self.fail_lanes_without_signal();
        }
        let is_whole = self
            .lanes
            .iter()
            .all(|lane| lane.failures.primary().is_none());
        self.settle(if is_whole {
            MeetingState::Completed
        } else {
            MeetingState::Partial
        });
    }

    fn fail_lanes_without_signal(&mut self) {
        for source in self.configured_sources() {
            let lane = self.lane(source);
            if lane.saw_signal || lane.failures.primary().is_some() {
                continue;
            }
            let failure = if lane.archive_has_frames == Some(true) {
                lane_failure(
                    FailureModule::Session,
                    code::SOURCE_SILENT,
                    source,
                    "delivered buffers but every sample was zero; check the device is not muted and no other app holds it exclusively",
                )
            } else {
                lane_failure(
                    FailureModule::Session,
                    code::NO_AUDIO_FRAMES,
                    source,
                    "captured_frames=0, asked_frames=at_least_1",
                )
            };
            self.note_failure(source, &failure);
        }
    }

    fn deadline_passed(&mut self) {
        let allowed = self.deadline_seconds.unwrap_or_default();
        match self.phase {
            Phase::SettlingRecognition => {
                for source in LANE_ORDER {
                    self.abandon_recognition(source, allowed);
                }
            }
            Phase::SettlingLabels => {
                for source in LANE_ORDER {
                    let failure = lane_failure(
                        FailureModule::Session,
                        code::LABELLING_DEADLINE,
                        source,
                        format!("labelling finalization exceeded allowed={allowed}s"),
                    );
                    self.stop_labelling(source, failure);
                }
            }
            Phase::DecodingArchive => self.decode_deadline_passed(allowed),
            _ => {}
        }
    }

    fn fail_lane(&mut self, source: Source, failure: &Failure) {
        self.finish_feeding(source);
        self.note_failure(source, failure);
    }

    fn note_failure(&mut self, source: Source, failure: &Failure) {
        if self.lane(source).failures.record(failure) {
            self.emit_source_state(source, SourceState::Failed(failure.clone()));
            self.emit(Event::SourceFailed(source, failure.clone()));
        }
    }

    fn interrupt_start(&mut self) {
        if self.pending_call == Some(Call::Start) && !self.is_abandoned() {
            self.return_call(Err(Failure::new(
                FailureModule::Session,
                code::START_CANCELLED,
                "meeting start was interrupted by stop or cancel",
            )));
        }
    }

    fn fail_call(&mut self, failure: Failure) {
        self.call_failure = Some(failure);
        self.abandon(MeetingState::Failed);
    }

    fn abandon(&mut self, state: MeetingState) {
        if self.is_abandoned_or_closing() {
            return;
        }
        let has_opened_capture = self.phase != Phase::Preparing;
        self.phase = Phase::Abandoning(state);
        self.decode = None;
        self.disarm_deadline();
        self.request(Request::CancelTake);
        self.close_captures();
        match self.archive {
            Archive::Open if has_opened_capture => self.close_archive(),
            Archive::Closing => {}
            Archive::Off | Archive::Open | Archive::Closed => self.archive = Archive::Off,
        }
    }

    fn close_captures(&mut self) {
        for source in LANE_ORDER {
            let lane = self.lane(source);
            if matches!(lane.capture, Capture::Opening | Capture::Open) {
                lane.capture = Capture::Closing;
                self.request(Request::StopCapture { source });
            }
        }
    }

    fn close_archive(&mut self) {
        if self.archive == Archive::Open {
            self.archive = Archive::Closing;
            self.request(Request::CloseArchive);
        }
    }

    fn settle(&mut self, state: MeetingState) {
        self.phase = Phase::Settled;
        let result = self.result_for(state);
        self.emit(Event::StateChanged(state));
        self.emit(Event::Finished(Box::new(result.clone())));
        let outcome = self.call_failure.take().map_or(Ok(()), Err);
        self.return_call(outcome);
        self.effects.push(Effect::Settled(Box::new(result.clone())));
        self.result = Some(result);
    }

    fn result_for(&mut self, state: MeetingState) -> MeetingResult {
        let duration_seconds = self.duration_seconds();
        let mut raw_segments = mem::take(&mut self.segments);
        let mut labelled_windows = mem::take(&mut self.labelled_windows);
        raw_segments.sort_by(Segment::transcript_order);
        labelled_windows.sort_by_key(|window| (window.source, window.index));

        let mut result = MeetingResult {
            state,
            duration_seconds,
            ..MeetingResult::idle()
        };
        for lane in &self.lanes {
            if let Some(failure) = lane.failures.primary() {
                result.source_failures.insert(lane.source, failure.clone());
            }
            if let Some(has_frames) = lane.archive_has_frames {
                result
                    .archive_contains_frames
                    .insert(lane.source, has_frames);
            }
        }
        if self.is_replay {
            if matches!(state, MeetingState::Completed | MeetingState::Partial) {
                result.raw_segments = raw_segments;
            }
            return result;
        }
        result.lane_outcomes = self
            .lanes
            .iter()
            .map(|lane| (lane.source, lane.outcome()))
            .collect();
        result.labelling_complete = self
            .lanes
            .iter()
            .filter_map(|lane| Some((lane.source, lane.labels_cover_the_lane(&labelled_windows)?)))
            .collect::<BTreeMap<_, _>>();
        result.raw_segments = raw_segments;
        result.labelled_windows = labelled_windows;
        result.speakers = mem::take(&mut self.speakers);
        result
    }

    fn advance(&mut self) {
        loop {
            match self.phase {
                Phase::StoppingCapture if self.captures_are_closed() => self.finish_capture(),
                Phase::ClosingForDecode if self.archive != Archive::Closing => {
                    let sources = self.configured_sources();
                    self.decode_archives(sources);
                }
                Phase::SettlingRecognition if !self.has_open_recognition() => self.settle_labels(),
                Phase::SettlingLabels if !self.lanes.iter().any(Lane::labels_are_running) => {
                    self.close_after_labels();
                }
                Phase::ClosingArchive if self.archive != Archive::Closing => self.finish_take(),
                Phase::Abandoning(state)
                    if self.captures_are_closed() && self.archive != Archive::Closing =>
                {
                    self.settle(state);
                }
                _ => return,
            }
        }
    }

    fn arm_deadline(&mut self) {
        self.disarm_deadline();
        if let Some(seconds) = self.deadline_seconds {
            self.last_timer += 1;
            let timer = TimerId(self.last_timer);
            self.deadline = Some(timer);
            self.request(Request::StartTimer { timer, seconds });
        }
    }

    fn disarm_deadline(&mut self) {
        if let Some(timer) = self.deadline.take() {
            self.request(Request::CancelTimer { timer });
        }
    }

    fn release(&mut self, segments: Vec<Segment>) {
        for segment in segments {
            self.segments.push(segment.clone());
            self.emit(Event::TranscriptSegment(segment));
        }
    }

    fn return_call(&mut self, result: Result<(), Failure>) {
        if let Some(call) = self.pending_call.take() {
            self.effects.push(Effect::Returned { call, result });
        }
    }

    fn emit_source_state(&mut self, source: Source, state: SourceState) {
        let lane = self.lane(source);
        if lane.last_state.as_ref() != Some(&state) {
            lane.last_state = Some(state.clone());
            self.emit(Event::SourceState(source, state));
        }
    }

    fn emit(&mut self, event: Event) {
        self.effects.push(Effect::Emit(event));
    }

    fn request(&mut self, request: Request) {
        self.effects.push(Effect::Request {
            epoch: self.epoch,
            request,
        });
    }

    fn lane(&mut self, source: Source) -> &mut Lane {
        let [system, microphone] = &mut self.lanes;
        match source {
            Source::System => system,
            Source::Microphone => microphone,
        }
    }

    fn configured_sources(&self) -> Vec<Source> {
        self.lanes
            .iter()
            .filter(|lane| lane.is_configured)
            .map(|lane| lane.source)
            .collect()
    }

    fn elapsed_seconds(&self) -> f64 {
        (self.now_seconds - self.started_at).max(0.0)
    }

    fn captures_are_closed(&self) -> bool {
        self.lanes
            .iter()
            .all(|lane| matches!(lane.capture, Capture::Unopened | Capture::Closed))
    }

    fn has_open_recognition(&self) -> bool {
        self.lanes
            .iter()
            .any(|lane| lane.recognition.has_open_streams())
    }

    fn accepts_text(&self) -> bool {
        !self.is_abandoned_or_closing()
    }

    fn is_abandoned(&self) -> bool {
        matches!(self.phase, Phase::Abandoning(_) | Phase::Settled)
    }

    fn is_abandoned_or_closing(&self) -> bool {
        self.is_abandoned() || self.phase == Phase::ClosingArchive
    }
}
