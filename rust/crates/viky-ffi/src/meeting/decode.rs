use std::collections::{BTreeMap, BTreeSet};

use viky_meeting::{
    ArchiveSummary, Audio, Completion, DeviceSelection, DiarizerShape, Epoch, Failure, Grid, Input,
    LabelResult, LabelledWindow, LabellingPlan, LaneConfig, MeetingConfig, OfflineLabelling,
    OperationId, Pass, RepairPlan, ReplayRequest, SeamRepair, Segment, SegmentId, Source,
    SpeakerId, SpeakerProfile, StartRequest, TextState, TimerId, WindowIndex,
};

use super::abi::*;
use crate::abi::{
    VE_TRANSCRIPT_FINAL, VE_TRANSCRIPT_LOCKED, VE_TRANSCRIPT_PREVIEW, VeFailure, VeSamples,
};
use crate::decode::{InvalidInput, failure, flag, optional_text, record, required_text, span};

type Decoded<T> = Result<T, InvalidInput>;

pub(crate) struct Step {
    pub(crate) now_seconds: f64,
    pub(crate) input: Input,
}

pub(crate) enum TranscriptStep {
    Add {
        raw: Vec<Segment>,
        windows: Vec<LabelledWindow>,
    },
    Rename {
        from: SpeakerId,
        to: SpeakerId,
    },
}

pub(crate) fn config(raw: &VeMeetingConfig) -> Decoded<MeetingConfig> {
    let microphone = LaneConfig {
        streaming: flag(raw.microphone_streaming)?,
        window_seconds: raw.microphone_window_seconds,
    };
    Ok(MeetingConfig {
        system: LaneConfig {
            streaming: flag(raw.system_streaming)?,
            window_seconds: raw.system_window_seconds,
        },
        microphone: flag(raw.has_microphone)?.then_some(microphone),
        labels_speakers: flag(raw.labels_speakers)?,
        finalization_deadline_seconds: flag(raw.has_finalization_deadline)?
            .then_some(raw.finalization_deadline_seconds),
    })
}

pub(crate) unsafe fn step(raw: &VeMeetingInput) -> Decoded<Step> {
    if !raw.now_seconds.is_finite() {
        return Err(InvalidInput);
    }
    let input = match raw.tag {
        VE_MEETING_INPUT_START => Input::Start(unsafe { start(raw) }?),
        VE_MEETING_INPUT_REPLAY => Input::Replay(ReplayRequest {
            id_seed: raw.id_seed,
            sources: sources(raw.sources)?,
        }),
        VE_MEETING_INPUT_STOP_ARCHIVING => Input::StopArchiving,
        VE_MEETING_INPUT_STOP => Input::Stop,
        VE_MEETING_INPUT_CANCEL => Input::Cancel,
        _ => Input::Completion {
            epoch: Epoch(raw.epoch),
            completion: unsafe { completion(raw) }?,
        },
    };
    Ok(Step {
        now_seconds: raw.now_seconds,
        input,
    })
}

pub(crate) unsafe fn transcript_step(raw: &VeMeetingTranscriptInput) -> Decoded<TranscriptStep> {
    match raw.tag {
        VE_MEETING_TRANSCRIPT_ADD => Ok(TranscriptStep::Add {
            raw: unsafe { segments(raw.segments, raw.segment_count) }?,
            windows: unsafe { span(raw.windows, raw.window_count) }?
                .iter()
                .map(|window| unsafe { labelled_window(window) })
                .collect::<Decoded<_>>()?,
        }),
        VE_MEETING_TRANSCRIPT_RENAME => Ok(TranscriptStep::Rename {
            from: SpeakerId::new(unsafe { required_text(raw.from) }?),
            to: SpeakerId::new(unsafe { required_text(raw.to) }?),
        }),
        _ => Err(InvalidInput),
    }
}

pub(crate) unsafe fn pass(raw: &VeMeetingPass) -> Decoded<Pass> {
    let max_turn_seconds = positive(raw.max_turn_seconds)?;
    match raw.tag {
        VE_MEETING_PASS_LABEL => Ok(Pass::Labelling(OfflineLabelling::new(LabellingPlan {
            id_seed: raw.id_seed,
            lane_samples: unsafe { archive_summary(raw.archive_lanes, raw.archive_lane_count) }?
                .frame_counts,
            known_speakers: unsafe { speaker_profiles(raw.speakers, raw.speaker_count) }?,
            block_seconds: positive(raw.block_seconds)?,
            max_turn_seconds,
        }))),
        VE_MEETING_PASS_REPAIR_SEAMS => Ok(Pass::SeamRepair(SeamRepair::new(RepairPlan {
            segments: unsafe { segments(raw.segments, raw.segment_count) }?,
            archived: unsafe { span(raw.archive_lanes, raw.archive_lane_count) }?
                .iter()
                .map(|lane| source(lane.source))
                .collect::<Decoded<_>>()?,
            grid: Grid::new(raw.grid_seconds),
            max_turn_seconds,
        }))),
        _ => Err(InvalidInput),
    }
}

fn positive(value: f64) -> Decoded<f64> {
    if value.is_finite() && value > 0.0 {
        Ok(value)
    } else {
        Err(InvalidInput)
    }
}

pub(crate) unsafe fn completion(raw: &VeMeetingInput) -> Decoded<Completion> {
    Ok(match raw.tag {
        VE_MEETING_INPUT_RECOGNIZER_PREPARED => Completion::RecognizerPrepared {
            source: source(raw.source)?,
            result: unsafe { outcome(raw.failure) }?,
        },
        VE_MEETING_INPUT_CAPTURE_STARTED => Completion::CaptureStarted {
            source: source(raw.source)?,
            result: unsafe { outcome(raw.failure) }?,
        },
        VE_MEETING_INPUT_CAPTURED => Completion::Captured {
            source: source(raw.source)?,
            start_seconds: raw.start_seconds,
            end_seconds: raw.end_seconds,
            samples: unsafe { audio(raw.samples) }?,
        },
        VE_MEETING_INPUT_CAPTURE_ENDED => Completion::CaptureEnded {
            source: source(raw.source)?,
            failure: unsafe { outcome(raw.failure) }?.err(),
        },
        VE_MEETING_INPUT_CAPTURE_STOPPED => Completion::CaptureStopped {
            source: source(raw.source)?,
        },
        VE_MEETING_INPUT_ARCHIVE_APPENDED => Completion::ArchiveAppended {
            source: source(raw.source)?,
            result: unsafe { outcome(raw.failure) }?,
        },
        VE_MEETING_INPUT_ARCHIVE_CLOSED => Completion::ArchiveClosed(unsafe {
            archive_summary(raw.archive_lanes, raw.archive_lane_count)
        }?),
        VE_MEETING_INPUT_DIARIZER_OPENED => Completion::DiarizerOpened {
            source: source(raw.source)?,
            result: match unsafe { outcome(raw.failure) }? {
                Ok(()) => Ok(diarizer(unsafe { record(raw.diarizer) }?)?),
                Err(failure) => Err(failure),
            },
        },
        VE_MEETING_INPUT_LABEL_PROBABILITIES
        | VE_MEETING_INPUT_LABEL_EMBEDDING
        | VE_MEETING_INPUT_LABEL_TEXT
        | VE_MEETING_INPUT_LABEL_FAILED => Completion::Labelled {
            source: source(raw.source)?,
            operation: OperationId(raw.operation),
            result: unsafe { label_result(raw) }?,
        },
        VE_MEETING_INPUT_RECOGNITION_CONSUMED => Completion::RecognitionConsumed {
            source: source(raw.source)?,
            window: WindowIndex(raw.window),
            samples: usize::try_from(raw.sample).map_err(|_| InvalidInput)?,
        },
        VE_MEETING_INPUT_RECOGNIZED => Completion::Recognized {
            source: source(raw.source)?,
            window: WindowIndex(raw.window),
            text: unsafe { required_text(raw.text) }?,
            state: text_state(raw.text_state)?,
        },
        VE_MEETING_INPUT_RECOGNITION_ENDED => Completion::RecognitionEnded {
            source: source(raw.source)?,
            window: WindowIndex(raw.window),
            failure: unsafe { outcome(raw.failure) }?.err(),
        },
        VE_MEETING_INPUT_ARCHIVE_INSPECTED => Completion::ArchiveInspected {
            source: source(raw.source)?,
            result: unsafe { outcome(raw.failure) }?.map(|()| raw.sample),
        },
        VE_MEETING_INPUT_ARCHIVE_READ => Completion::ArchiveRead {
            source: source(raw.source)?,
            start_sample: raw.sample,
            result: match unsafe { outcome(raw.failure) }? {
                Ok(()) => Ok(unsafe { audio(raw.samples) }?),
                Err(failure) => Err(failure),
            },
        },
        VE_MEETING_INPUT_TIMER_FIRED => Completion::TimerFired(TimerId(raw.operation)),
        _ => return Err(InvalidInput),
    })
}

unsafe fn start(raw: &VeMeetingInput) -> Decoded<StartRequest> {
    let request = unsafe { record(raw.start) }?;
    let device = if flag(request.has_device)? {
        DeviceSelection::Device {
            uid: unsafe { required_text(request.device_uid) }?,
            model_id: unsafe { optional_text(request.device_model) }?,
        }
    } else {
        DeviceSelection::SystemDefault
    };
    Ok(StartRequest {
        id_seed: raw.id_seed,
        archives_audio: flag(request.archives_audio)?,
        microphone_device: device,
        known_speakers: unsafe { speaker_profiles(request.speakers, request.speaker_count) }?,
    })
}

unsafe fn label_result(raw: &VeMeetingInput) -> Decoded<Result<LabelResult, Failure>> {
    Ok(match raw.tag {
        VE_MEETING_INPUT_LABEL_PROBABILITIES => Ok(LabelResult::Probabilities(
            unsafe { values(raw.samples) }?.to_vec(),
        )),
        VE_MEETING_INPUT_LABEL_EMBEDDING => Ok(LabelResult::Embedding(
            unsafe { values(raw.samples) }?.to_vec(),
        )),
        VE_MEETING_INPUT_LABEL_TEXT => Ok(LabelResult::Text(unsafe { required_text(raw.text) }?)),
        _ => Err(unsafe { failure(raw.failure) }?.into()),
    })
}

unsafe fn archive_summary(
    lanes: *const VeMeetingArchiveLane,
    count: u64,
) -> Decoded<ArchiveSummary> {
    let mut summary = ArchiveSummary {
        frame_counts: BTreeMap::new(),
        failures: BTreeMap::new(),
    };
    for lane in unsafe { span(lanes, count) }? {
        let source = source(lane.source)?;
        if flag(lane.has_frame_count)? {
            summary.frame_counts.insert(source, lane.frame_count);
        }
        if let Err(failure) = unsafe { outcome(lane.failure) }? {
            summary.failures.insert(source, failure);
        }
    }
    Ok(summary)
}

fn diarizer(raw: &VeMeetingDiarizer) -> Decoded<DiarizerShape> {
    Ok(DiarizerShape {
        slot_count: usize::try_from(raw.slot_count).map_err(|_| InvalidInput)?,
        frame_seconds: raw.frame_seconds,
        embeds_voices: flag(raw.embeds_voices)?,
    })
}

unsafe fn speaker_profiles(
    data: *const VeMeetingSpeaker,
    count: u64,
) -> Decoded<Vec<SpeakerProfile>> {
    unsafe { span(data, count) }?
        .iter()
        .map(|speaker| unsafe { speaker_profile(speaker) })
        .collect()
}

unsafe fn speaker_profile(raw: &VeMeetingSpeaker) -> Decoded<SpeakerProfile> {
    Ok(SpeakerProfile {
        id: SpeakerId::new(unsafe { required_text(raw.id) }?),
        name: unsafe { optional_text(raw.name) }?,
        embedding: unsafe { values(raw.embedding) }?.to_vec(),
    })
}

unsafe fn labelled_window(raw: &VeMeetingWindow) -> Decoded<LabelledWindow> {
    Ok(LabelledWindow {
        source: source(raw.source)?,
        index: WindowIndex(raw.index),
        start_seconds: raw.start_seconds,
        end_seconds: raw.end_seconds,
        segments: unsafe { segments(raw.segments, raw.segment_count) }?,
    })
}

unsafe fn segments(data: *const VeMeetingSegment, count: u64) -> Decoded<Vec<Segment>> {
    unsafe { span(data, count) }?
        .iter()
        .map(|raw| {
            Segment::new(
                SegmentId::from_bytes(raw.id),
                source(raw.source)?,
                raw.start_seconds,
                raw.end_seconds,
                &unsafe { required_text(raw.text) }?,
                unsafe { optional_text(raw.speaker) }?.map(SpeakerId::new),
            )
            .ok_or(InvalidInput)
        })
        .collect()
}

unsafe fn outcome(raw: *const VeFailure) -> Decoded<Result<(), Failure>> {
    if raw.is_null() {
        return Ok(Ok(()));
    }
    Ok(Err(unsafe { failure(raw) }?.into()))
}

unsafe fn audio(raw: VeSamples) -> Decoded<Audio> {
    Ok(Audio::from(unsafe { values(raw) }?))
}

unsafe fn values<'a>(raw: VeSamples) -> Decoded<&'a [f32]> {
    unsafe { span(raw.data, raw.count) }
}

fn source(raw: u32) -> Decoded<Source> {
    match raw {
        VE_MEETING_SOURCE_MICROPHONE => Ok(Source::Microphone),
        VE_MEETING_SOURCE_SYSTEM => Ok(Source::System),
        _ => Err(InvalidInput),
    }
}

fn sources(mask: u32) -> Decoded<BTreeSet<Source>> {
    if mask & !(VE_MEETING_SOURCE_MICROPHONE | VE_MEETING_SOURCE_SYSTEM) != 0 {
        return Err(InvalidInput);
    }
    let microphone = mask & VE_MEETING_SOURCE_MICROPHONE != 0;
    let system = mask & VE_MEETING_SOURCE_SYSTEM != 0;
    Ok(microphone
        .then_some(Source::Microphone)
        .into_iter()
        .chain(system.then_some(Source::System))
        .collect())
}

fn text_state(raw: u32) -> Decoded<TextState> {
    match raw {
        VE_TRANSCRIPT_PREVIEW => Ok(TextState::Preview),
        VE_TRANSCRIPT_LOCKED => Ok(TextState::Locked),
        VE_TRANSCRIPT_FINAL => Ok(TextState::Final),
        _ => Err(InvalidInput),
    }
}
