use std::ptr;
use std::slice;

use viky_meeting::{
    DeviceSelection, Input, LaneConfig, MeetingConfig, MeetingSession, StartRequest,
};

use super::abi::*;
use super::encode::OwnedBatch;
use super::registry::{MeetingSlot, Refusal};
use super::{
    ve_meeting_close, ve_meeting_create, ve_meeting_grid_seconds, ve_meeting_pass_close,
    ve_meeting_pass_create, ve_meeting_pass_step, ve_meeting_release, ve_meeting_step,
    ve_meeting_transcript_apply, ve_meeting_transcript_close, ve_meeting_transcript_create,
};
use crate::abi::*;

const CONFIG: VeMeetingConfig = VeMeetingConfig {
    abi_revision: VE_ABI_REVISION,
    system_streaming: 1,
    has_microphone: 1,
    microphone_streaming: 1,
    labels_speakers: 0,
    has_finalization_deadline: 1,
    system_window_seconds: 30.0,
    microphone_window_seconds: 30.0,
    finalization_deadline_seconds: 5.0,
};

const START: VeMeetingStart = VeMeetingStart {
    archives_audio: 1,
    has_device: 0,
    device_uid: VeText::ABSENT,
    device_model: VeText::ABSENT,
    speakers: ptr::null(),
    speaker_count: 0,
};

fn input(tag: u32) -> VeMeetingInput {
    VeMeetingInput {
        tag,
        source: VE_MEETING_SOURCE_SYSTEM,
        text_state: 0,
        sources: 0,
        epoch: 1,
        now_seconds: 10.0,
        window: 0,
        operation: 0,
        sample: 0,
        start_seconds: 0.0,
        end_seconds: 0.0,
        id_seed: [7; 16],
        samples: NO_SAMPLES,
        text: VeText::ABSENT,
        failure: ptr::null(),
        start: ptr::null(),
        diarizer: ptr::null(),
        archive_lanes: ptr::null(),
        archive_lane_count: 0,
    }
}

fn text(value: &str) -> VeText {
    VeText {
        data: value.as_ptr(),
        count: value.len() as u64,
        present: 1,
        reserved: 0,
    }
}

fn string(text: VeText) -> Option<String> {
    (text.present == 1).then(|| {
        let bytes = unsafe { slice::from_raw_parts(text.data, text.count as usize) };
        String::from_utf8(bytes.to_vec()).unwrap()
    })
}

struct Batch(VeMeetingBatch);

impl Batch {
    fn effects(&self) -> &[VeMeetingEffect] {
        if self.0.effect_count == 0 {
            return &[];
        }
        unsafe { slice::from_raw_parts(self.0.effects, self.0.effect_count as usize) }
    }

    fn segments(&self) -> &[VeMeetingSegment] {
        if self.0.segment_count == 0 {
            return &[];
        }
        unsafe { slice::from_raw_parts(self.0.segments, self.0.segment_count as usize) }
    }

    fn tags(&self) -> Vec<u32> {
        self.effects().iter().map(|effect| effect.tag).collect()
    }

    fn find(&self, tag: u32) -> &VeMeetingEffect {
        self.effects()
            .iter()
            .find(|effect| effect.tag == tag)
            .unwrap_or_else(|| panic!("no effect {tag} among {:?}", self.tags()))
    }
}

impl Drop for Batch {
    fn drop(&mut self) {
        unsafe {
            ve_meeting_release(&raw mut self.0);
            ve_meeting_release(&raw mut self.0);
        }
        assert!(self.0.storage.is_null());
    }
}

fn create(config: &VeMeetingConfig) -> (i32, u64, Batch) {
    let mut meeting = u64::MAX;
    let mut batch = Batch(VeMeetingBatch::EMPTY);
    let status = unsafe { ve_meeting_create(config, &raw mut meeting, &raw mut batch.0) };
    (status, meeting, batch)
}

fn step(meeting: u64, input: &VeMeetingInput) -> (i32, Batch) {
    let mut batch = Batch(VeMeetingBatch::EMPTY);
    let status = unsafe { ve_meeting_step(meeting, input, &raw mut batch.0) };
    (status, batch)
}

fn started() -> u64 {
    let (status, meeting, _) = create(&CONFIG);
    assert_eq!(status, VE_STATUS_OK);
    let (status, _) = step(
        meeting,
        &VeMeetingInput {
            start: &START,
            ..input(VE_MEETING_INPUT_START)
        },
    );
    assert_eq!(status, VE_STATUS_OK);
    meeting
}

fn recording() -> u64 {
    let meeting = started();
    for tag in [
        VE_MEETING_INPUT_RECOGNIZER_PREPARED,
        VE_MEETING_INPUT_CAPTURE_STARTED,
    ] {
        for source in [VE_MEETING_SOURCE_SYSTEM, VE_MEETING_SOURCE_MICROPHONE] {
            let completed = VeMeetingInput {
                source,
                ..input(tag)
            };
            assert_eq!(step(meeting, &completed).0, VE_STATUS_OK);
        }
    }
    meeting
}

#[test]
fn captured_audio_text_and_the_result_cross_the_boundary() {
    let meeting = recording();
    let samples = vec![0.5_f32; 16_000];
    let (status, captured) = step(
        meeting,
        &VeMeetingInput {
            start_seconds: 10.0,
            end_seconds: 11.0,
            samples: VeSamples {
                data: samples.as_ptr(),
                count: 16_000,
            },
            ..input(VE_MEETING_INPUT_CAPTURED)
        },
    );
    assert_eq!(status, VE_STATUS_OK);
    let fed = captured.find(VE_MEETING_EFFECT_FEED_RECOGNITION);
    assert_eq!(
        (fed.epoch, fed.source, fed.window),
        (1, VE_MEETING_SOURCE_SYSTEM, 0)
    );
    let copied = unsafe { slice::from_raw_parts(fed.samples.data, fed.samples.count as usize) };
    assert_eq!(copied, samples);
    assert_ne!(copied.as_ptr(), samples.as_ptr());

    let (_, recognized) = step(
        meeting,
        &VeMeetingInput {
            text: text("ciao 👋"),
            text_state: VE_TRANSCRIPT_FINAL,
            ..input(VE_MEETING_INPUT_RECOGNIZED)
        },
    );
    let segment = unsafe {
        &*recognized
            .find(VE_MEETING_EFFECT_TRANSCRIPT_SEGMENT)
            .segment
    };
    assert_eq!(string(segment.text).as_deref(), Some("ciao 👋"));
    assert_eq!((segment.start_seconds, segment.end_seconds), (0.0, 1.0));
    assert_eq!(segment.speaker.present, 0);
    let identity = segment.id;

    let (_, cancelled) = step(meeting, &input(VE_MEETING_INPUT_CANCEL));
    assert!(cancelled.tags().contains(&VE_MEETING_EFFECT_CANCEL_TAKE));
    for source in [VE_MEETING_SOURCE_SYSTEM, VE_MEETING_SOURCE_MICROPHONE] {
        step(
            meeting,
            &VeMeetingInput {
                source,
                ..input(VE_MEETING_INPUT_CAPTURE_STOPPED)
            },
        );
    }
    let lanes = [VeMeetingArchiveLane {
        source: VE_MEETING_SOURCE_SYSTEM,
        has_frame_count: 1,
        frame_count: 16_000,
        failure: ptr::null(),
    }];
    let (_, finished) = step(
        meeting,
        &VeMeetingInput {
            archive_lanes: lanes.as_ptr(),
            archive_lane_count: 1,
            ..input(VE_MEETING_INPUT_ARCHIVE_CLOSED)
        },
    );
    let result = unsafe { &*finished.find(VE_MEETING_EFFECT_SETTLED).result };
    assert_eq!(result.state, VE_MEETING_STATE_CANCELLED);
    assert_eq!(result.segment_count, 1);
    assert_eq!(unsafe { (*result.segments).id }, identity);
    let lanes = unsafe { slice::from_raw_parts(result.lanes, result.lane_count as usize) };
    let reported: Vec<_> = lanes
        .iter()
        .map(|lane| (lane.source, lane.outcome, lane.archive_has_frames))
        .collect();
    assert_eq!(
        reported,
        [
            (
                VE_MEETING_SOURCE_MICROPHONE,
                VE_MEETING_OUTCOME_EMPTY,
                VE_MEETING_FACT_UNREPORTED,
            ),
            (
                VE_MEETING_SOURCE_SYSTEM,
                VE_MEETING_OUTCOME_CAPTURED,
                VE_MEETING_FACT_YES,
            ),
        ]
    );

    assert_eq!(ve_meeting_close(meeting), VE_STATUS_OK);
    assert_eq!(ve_meeting_close(meeting), VE_STATUS_STALE_HANDLE);
    assert_eq!(
        step(meeting, &input(VE_MEETING_INPUT_STOP)).0,
        VE_STATUS_STALE_HANDLE
    );
}

#[test]
fn a_provider_failure_returns_to_the_caller_with_its_retry_details() {
    let meeting = started();
    let failure = VeFailure {
        module: VE_MODULE_STT,
        kind: VE_FAILURE_RECOVERABLE,
        code: text("http-429"),
        message: text("busy"),
        underlying: text("socket"),
        retry_after_seconds: 2.5,
        has_retry_after: 1,
        retryable: VE_RETRYABLE_YES,
    };
    let (_, failed) = step(
        meeting,
        &VeMeetingInput {
            failure: &raw const failure,
            ..input(VE_MEETING_INPUT_RECOGNIZER_PREPARED)
        },
    );
    let returned = failed.find(VE_MEETING_EFFECT_RETURNED);
    assert_eq!(returned.call, VE_MEETING_CALL_START);
    let returned = unsafe { &*returned.failure };
    assert_eq!(string(returned.code).as_deref(), Some("http-429"));
    assert_eq!(string(returned.underlying).as_deref(), Some("socket"));
    assert_eq!(
        (returned.has_retry_after, returned.retry_after_seconds),
        (1, 2.5)
    );
    assert_eq!(returned.retryable, VE_RETRYABLE_YES);
    assert_eq!(ve_meeting_close(meeting), VE_STATUS_OK);
}

#[test]
fn creation_refuses_an_unknown_abi_flag_or_window() {
    for (config, expected) in [
        (
            VeMeetingConfig {
                abi_revision: VE_ABI_REVISION + 1,
                ..CONFIG
            },
            VE_STATUS_INCOMPATIBLE_ABI,
        ),
        (
            VeMeetingConfig {
                labels_speakers: 2,
                ..CONFIG
            },
            VE_STATUS_INVALID_INPUT,
        ),
        (
            VeMeetingConfig {
                system_window_seconds: f64::NAN,
                ..CONFIG
            },
            VE_STATUS_POLICY_REJECTED,
        ),
    ] {
        let (status, meeting, batch) = create(&config);
        assert_eq!((status, meeting), (expected, 0));
        assert_eq!(
            batch.effects().len(),
            usize::from(expected == VE_STATUS_POLICY_REJECTED)
        );
    }
}

#[test]
fn malformed_inputs_are_refused_without_moving_the_meeting() {
    let meeting = started();
    let sample = 0.5_f32;
    let invalid_utf8 = [0xFF_u8];
    for malformed in [
        input(0),
        input(VE_MEETING_INPUT_START),
        input(VE_MEETING_INPUT_DIARIZER_OPENED),
        input(VE_MEETING_INPUT_LABEL_FAILED),
        VeMeetingInput {
            now_seconds: f64::NAN,
            ..input(VE_MEETING_INPUT_STOP)
        },
        VeMeetingInput {
            source: 3,
            ..input(VE_MEETING_INPUT_RECOGNIZER_PREPARED)
        },
        VeMeetingInput {
            sources: 4,
            ..input(VE_MEETING_INPUT_REPLAY)
        },
        VeMeetingInput {
            samples: VeSamples {
                data: ptr::null(),
                count: 1,
            },
            ..input(VE_MEETING_INPUT_CAPTURED)
        },
        VeMeetingInput {
            samples: VeSamples {
                data: &raw const sample,
                count: u64::MAX,
            },
            ..input(VE_MEETING_INPUT_CAPTURED)
        },
        VeMeetingInput {
            text: VeText {
                data: invalid_utf8.as_ptr(),
                count: 1,
                present: 1,
                reserved: 0,
            },
            text_state: VE_TRANSCRIPT_FINAL,
            ..input(VE_MEETING_INPUT_RECOGNIZED)
        },
    ] {
        let (status, batch) = step(meeting, &malformed);
        assert_eq!(status, VE_STATUS_INVALID_INPUT, "tag {}", malformed.tag);
        assert!(batch.effects().is_empty());
    }
    let prepared = VeMeetingInput {
        source: VE_MEETING_SOURCE_MICROPHONE,
        ..input(VE_MEETING_INPUT_RECOGNIZER_PREPARED)
    };
    step(meeting, &prepared);
    let (status, opened) = step(meeting, &input(VE_MEETING_INPUT_RECOGNIZER_PREPARED));
    assert_eq!(status, VE_STATUS_OK);
    opened.find(VE_MEETING_EFFECT_START_SYSTEM_CAPTURE);
    assert_eq!(ve_meeting_close(meeting), VE_STATUS_OK);
}

#[test]
fn null_arguments_are_refused() {
    let mut meeting = 0;
    let mut batch = VeMeetingBatch::EMPTY;
    unsafe {
        assert_eq!(
            ve_meeting_create(ptr::null(), &raw mut meeting, &raw mut batch),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(
            ve_meeting_step(1, ptr::null(), &raw mut batch),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(
            ve_meeting_step(1, &input(VE_MEETING_INPUT_STOP), ptr::null_mut()),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(
            ve_meeting_transcript_create(VE_ABI_REVISION, 30.0, ptr::null_mut()),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(
            ve_meeting_transcript_apply(1, ptr::null(), &raw mut batch),
            VE_STATUS_INVALID_INPUT
        );
        ve_meeting_release(ptr::null_mut());
    }
}

#[test]
fn a_second_start_is_rejected_with_its_reason() {
    let meeting = started();
    let (status, rejected) = step(
        meeting,
        &VeMeetingInput {
            start: &START,
            ..input(VE_MEETING_INPUT_START)
        },
    );
    assert_eq!(status, VE_STATUS_POLICY_REJECTED);
    let returned = rejected.find(VE_MEETING_EFFECT_RETURNED);
    assert_eq!(
        string(unsafe { (*returned.failure).code }).as_deref(),
        Some("meeting-already-active")
    );
    assert_eq!(ve_meeting_close(meeting), VE_STATUS_OK);
}

#[test]
fn a_panic_is_contained_settles_once_and_poisons_the_meeting() {
    let session = MeetingSession::new(MeetingConfig {
        system: LaneConfig {
            streaming: true,
            window_seconds: 30.0,
        },
        microphone: None,
        labels_speakers: false,
        finalization_deadline_seconds: None,
    })
    .unwrap();
    let mut slot = MeetingSlot::new(session);
    let start = |session: &mut MeetingSession| {
        session
            .step(
                10.0,
                Input::Start(StartRequest {
                    id_seed: [7; 16],
                    archives_audio: true,
                    microphone_device: DeviceSelection::SystemDefault,
                    known_speakers: Vec::new(),
                }),
            )
            .map_err(|_| Refusal::InvalidInput)
    };
    assert_eq!(slot.run(start).0, VE_STATUS_OK);

    let (status, settlement) = slot.run(|_| panic!("synthetic reducer panic"));
    assert_eq!(status, VE_STATUS_POISONED);
    let settlement = Batch(OwnedBatch::into_raw(settlement));
    assert_eq!(
        settlement.tags(),
        [
            VE_MEETING_EFFECT_STATE_CHANGED,
            VE_MEETING_EFFECT_FINISHED,
            VE_MEETING_EFFECT_RETURNED,
            VE_MEETING_EFFECT_SETTLED,
        ]
    );
    let returned = unsafe { &*settlement.find(VE_MEETING_EFFECT_RETURNED).failure };
    assert_eq!(returned.kind, VE_FAILURE_FATAL);

    let (status, repeated) = slot.run(start);
    assert_eq!(status, VE_STATUS_POISONED);
    assert_eq!(repeated.into_raw().effect_count, 0);
}

fn raw_segment(id: u8, source: u32, bounds: (f64, f64), words: &str) -> VeMeetingSegment {
    VeMeetingSegment {
        id: [id; 16],
        source,
        reserved: 0,
        start_seconds: bounds.0,
        end_seconds: bounds.1,
        text: text(words),
        speaker: VeText::ABSENT,
    }
}

fn apply(transcript: u64, input: &VeMeetingTranscriptInput) -> (i32, Batch) {
    let mut batch = Batch(VeMeetingBatch::EMPTY);
    let status = unsafe { ve_meeting_transcript_apply(transcript, input, &raw mut batch.0) };
    (status, batch)
}

#[test]
fn a_transcript_handle_projects_labels_and_renames() {
    const ADD: VeMeetingTranscriptInput = VeMeetingTranscriptInput {
        tag: VE_MEETING_TRANSCRIPT_ADD,
        reserved: 0,
        segments: ptr::null(),
        segment_count: 0,
        windows: ptr::null(),
        window_count: 0,
        from: VeText::ABSENT,
        to: VeText::ABSENT,
    };
    let mut transcript = 0;
    let status = unsafe {
        ve_meeting_transcript_create(
            VE_ABI_REVISION,
            ve_meeting_grid_seconds(),
            &raw mut transcript,
        )
    };
    assert_eq!(status, VE_STATUS_OK);

    let raw = [
        raw_segment(2, VE_MEETING_SOURCE_SYSTEM, (0.0, 30.0), "system zero"),
        raw_segment(1, VE_MEETING_SOURCE_MICROPHONE, (0.0, 30.0), "mic zero"),
        raw_segment(3, VE_MEETING_SOURCE_MICROPHONE, (30.0, 30.5), "mic one"),
        raw_segment(4, VE_MEETING_SOURCE_SYSTEM, (30.0, 31.0), "system one"),
    ];
    let words = |batch: &Batch| -> Vec<String> {
        batch
            .segments()
            .iter()
            .filter_map(|segment| string(segment.text))
            .collect()
    };
    let (_, merged) = apply(
        transcript,
        &VeMeetingTranscriptInput {
            segments: raw.as_ptr(),
            segment_count: 4,
            ..ADD
        },
    );
    assert_eq!(
        words(&merged),
        ["mic zero", "system zero", "mic one", "system one"]
    );

    let labelled = VeMeetingSegment {
        speaker: text("voice"),
        ..raw_segment(3, VE_MEETING_SOURCE_MICROPHONE, (30.0, 30.5), "relabelled")
    };
    let windows = [
        VeMeetingWindow {
            source: VE_MEETING_SOURCE_SYSTEM,
            reserved: 0,
            index: 0,
            start_seconds: 0.0,
            end_seconds: 30.0,
            segments: ptr::null(),
            segment_count: 0,
        },
        VeMeetingWindow {
            source: VE_MEETING_SOURCE_MICROPHONE,
            reserved: 0,
            index: 1,
            start_seconds: 30.0,
            end_seconds: 30.5,
            segments: &raw const labelled,
            segment_count: 1,
        },
    ];
    let (_, merged) = apply(
        transcript,
        &VeMeetingTranscriptInput {
            windows: windows.as_ptr(),
            window_count: 2,
            ..ADD
        },
    );
    assert_eq!(words(&merged), ["mic zero", "relabelled", "system one"]);
    assert_eq!(merged.segments()[1].id, [3; 16]);

    let (_, renamed) = apply(
        transcript,
        &VeMeetingTranscriptInput {
            tag: VE_MEETING_TRANSCRIPT_RENAME,
            from: text("voice"),
            to: text("maria"),
            ..ADD
        },
    );
    assert_eq!(
        string(renamed.segments()[1].speaker).as_deref(),
        Some("maria")
    );

    let reversed = raw_segment(5, VE_MEETING_SOURCE_SYSTEM, (2.0, 1.0), "reversed");
    let (status, refused) = apply(
        transcript,
        &VeMeetingTranscriptInput {
            segments: &raw const reversed,
            segment_count: 1,
            ..ADD
        },
    );
    assert_eq!(status, VE_STATUS_INVALID_INPUT);
    assert!(refused.segments().is_empty());

    assert_eq!(ve_meeting_transcript_close(transcript), VE_STATUS_OK);
    assert_eq!(apply(transcript, &ADD).0, VE_STATUS_STALE_HANDLE);
    let status = unsafe { ve_meeting_transcript_create(VE_ABI_REVISION, 0.0, &raw mut transcript) };
    assert_eq!((status, transcript), (VE_STATUS_POLICY_REJECTED, 0));
}

const PASS: VeMeetingPass = VeMeetingPass {
    abi_revision: VE_ABI_REVISION,
    tag: VE_MEETING_PASS_LABEL,
    id_seed: [7; 16],
    block_seconds: 300.0,
    max_turn_seconds: 60.0,
    grid_seconds: 30.0,
    archive_lanes: ptr::null(),
    archive_lane_count: 0,
    speakers: ptr::null(),
    speaker_count: 0,
    segments: ptr::null(),
    segment_count: 0,
};
const SYSTEM_SECOND: VeMeetingArchiveLane = VeMeetingArchiveLane {
    source: VE_MEETING_SOURCE_SYSTEM,
    has_frame_count: 1,
    frame_count: 16_000,
    failure: ptr::null(),
};

fn create_pass(request: &VeMeetingPass) -> (i32, u64, Batch) {
    let mut pass = u64::MAX;
    let mut batch = Batch(VeMeetingBatch::EMPTY);
    let status = unsafe { ve_meeting_pass_create(request, &raw mut pass, &raw mut batch.0) };
    (status, pass, batch)
}

fn step_pass(pass: u64, input: &VeMeetingInput) -> Batch {
    let mut batch = Batch(VeMeetingBatch::EMPTY);
    let status = unsafe { ve_meeting_pass_step(pass, input, &raw mut batch.0) };
    assert_eq!(status, VE_STATUS_OK);
    batch
}

fn samples(values: &[f32]) -> VeSamples {
    VeSamples {
        data: values.as_ptr(),
        count: values.len() as u64,
    }
}

#[test]
fn a_labelling_pass_reads_reports_and_returns_turns_with_voices() {
    let known = [1.0_f32, 0.0];
    let speaker = VeMeetingSpeaker {
        id: text("maria"),
        name: text("Maria"),
        embedding: samples(&known),
    };
    let lane = VeMeetingArchiveLane {
        frame_count: 160_000,
        ..SYSTEM_SECOND
    };
    let (status, pass, opening) = create_pass(&VeMeetingPass {
        archive_lanes: &raw const lane,
        archive_lane_count: 1,
        speakers: &raw const speaker,
        speaker_count: 1,
        ..PASS
    });
    assert_eq!(status, VE_STATUS_OK);
    assert_eq!(opening.tags(), [VE_MEETING_EFFECT_OPEN_DIARIZER]);

    let shape = VeMeetingDiarizer {
        slot_count: 1,
        frame_seconds: 0.5,
        embeds_voices: 1,
        reserved: 0,
    };
    let opened = step_pass(
        pass,
        &VeMeetingInput {
            diarizer: &raw const shape,
            ..input(VE_MEETING_INPUT_DIARIZER_OPENED)
        },
    );
    let read = opened.find(VE_MEETING_EFFECT_READ_ARCHIVE);
    assert_eq!((read.sample, read.sample_count), (0, 160_000));

    let audio = vec![0.5_f32; 160_000];
    let block = VeMeetingInput {
        samples: samples(&audio),
        ..input(VE_MEETING_INPUT_ARCHIVE_READ)
    };
    let diarize = step_pass(pass, &block);
    let frames = [0.9_f32; 20];
    let embed = step_pass(
        pass,
        &VeMeetingInput {
            operation: diarize.find(VE_MEETING_EFFECT_DIARIZE).operation,
            samples: samples(&frames),
            ..input(VE_MEETING_INPUT_LABEL_PROBABILITIES)
        },
    );
    let progressed = step_pass(
        pass,
        &VeMeetingInput {
            operation: embed.find(VE_MEETING_EFFECT_EMBED).operation,
            samples: samples(&known),
            ..input(VE_MEETING_INPUT_LABEL_EMBEDDING)
        },
    );
    let progress = progressed.find(VE_MEETING_EFFECT_PASS_PROGRESS);
    assert_eq!((progress.sample, progress.sample_count), (160_000, 160_000));
    let turn = step_pass(
        pass,
        &VeMeetingInput {
            operation: progressed.find(VE_MEETING_EFFECT_FINISH_DIARIZER).operation,
            ..input(VE_MEETING_INPUT_LABEL_PROBABILITIES)
        },
    );
    let done = step_pass(
        pass,
        &VeMeetingInput {
            operation: turn.find(VE_MEETING_EFFECT_DECODE_TURN).operation,
            text: text("ciao"),
            ..input(VE_MEETING_INPUT_LABEL_TEXT)
        },
    );
    let result = unsafe { &*done.find(VE_MEETING_EFFECT_PASS_FINISHED).result };
    assert_eq!((result.segment_count, result.speaker_count), (1, 1));
    let segment = unsafe { &*result.segments };
    assert_eq!((segment.start_seconds, segment.end_seconds), (0.0, 10.0));
    assert_eq!(string(segment.text).as_deref(), Some("ciao"));
    assert_eq!(string(segment.speaker).as_deref(), Some("maria"));
    assert_eq!(
        string(unsafe { (*result.speakers).name }).as_deref(),
        Some("Maria")
    );
    assert_eq!(ve_meeting_pass_close(pass), VE_STATUS_OK);
    assert_eq!(ve_meeting_pass_close(pass), VE_STATUS_STALE_HANDLE);
}

#[test]
fn a_seam_pass_keeps_the_first_identity_across_the_boundary() {
    let pieces = [
        VeMeetingSegment {
            speaker: text("voice"),
            ..raw_segment(2, VE_MEETING_SOURCE_SYSTEM, (30.0, 31.0), "after")
        },
        VeMeetingSegment {
            speaker: text("voice"),
            ..raw_segment(1, VE_MEETING_SOURCE_SYSTEM, (29.0, 30.0), "before")
        },
    ];
    let (status, pass, opening) = create_pass(&VeMeetingPass {
        tag: VE_MEETING_PASS_REPAIR_SEAMS,
        archive_lanes: &SYSTEM_SECOND,
        archive_lane_count: 1,
        segments: pieces.as_ptr(),
        segment_count: 2,
        ..PASS
    });
    assert_eq!(status, VE_STATUS_OK);
    let read = opening.find(VE_MEETING_EFFECT_READ_ARCHIVE);
    assert_eq!((read.sample, read.sample_count), (464_000, 32_000));
    let audio = vec![0.5_f32; 32_000];
    let turn = step_pass(
        pass,
        &VeMeetingInput {
            sample: 464_000,
            samples: samples(&audio),
            ..input(VE_MEETING_INPUT_ARCHIVE_READ)
        },
    );
    let done = step_pass(
        pass,
        &VeMeetingInput {
            operation: turn.find(VE_MEETING_EFFECT_DECODE_TURN).operation,
            text: text("joined"),
            ..input(VE_MEETING_INPUT_LABEL_TEXT)
        },
    );
    let result = unsafe { &*done.find(VE_MEETING_EFFECT_PASS_FINISHED).result };
    assert_eq!(result.segment_count, 1);
    let segment = unsafe { &*result.segments };
    assert_eq!(segment.id, [1; 16]);
    assert_eq!((segment.start_seconds, segment.end_seconds), (29.0, 31.0));
    assert_eq!(string(segment.text).as_deref(), Some("joined"));
    assert_eq!(ve_meeting_pass_close(pass), VE_STATUS_OK);
}

#[test]
fn a_lane_failure_leaves_the_pass_with_its_source() {
    let (_, pass, _) = create_pass(&VeMeetingPass {
        archive_lanes: &SYSTEM_SECOND,
        archive_lane_count: 1,
        ..PASS
    });
    let failure = VeFailure {
        module: VE_MODULE_STT,
        kind: VE_FAILURE_RECOVERABLE,
        code: text("meeting-diarizer-missing"),
        message: text("not installed"),
        underlying: VeText::ABSENT,
        retry_after_seconds: 0.0,
        has_retry_after: 0,
        retryable: VE_RETRYABLE_UNCLASSIFIED,
    };
    let failed = step_pass(
        pass,
        &VeMeetingInput {
            failure: &raw const failure,
            ..input(VE_MEETING_INPUT_DIARIZER_OPENED)
        },
    );
    assert_eq!(failed.tags(), [VE_MEETING_EFFECT_SOURCE_FAILED]);
    let effect = failed.find(VE_MEETING_EFFECT_SOURCE_FAILED);
    assert_eq!(effect.source, VE_MEETING_SOURCE_SYSTEM);
    assert_eq!(
        string(unsafe { (*effect.failure).code }).as_deref(),
        Some("meeting-diarizer-missing")
    );
    assert_eq!(ve_meeting_pass_close(pass), VE_STATUS_OK);
}

#[test]
fn a_pass_refuses_an_unknown_abi_tag_limit_or_segment() {
    let reversed = raw_segment(5, VE_MEETING_SOURCE_SYSTEM, (2.0, 1.0), "reversed");
    for (request, expected) in [
        (
            VeMeetingPass {
                abi_revision: VE_ABI_REVISION + 1,
                ..PASS
            },
            VE_STATUS_INCOMPATIBLE_ABI,
        ),
        (VeMeetingPass { tag: 0, ..PASS }, VE_STATUS_INVALID_INPUT),
        (
            VeMeetingPass {
                block_seconds: 0.0,
                ..PASS
            },
            VE_STATUS_INVALID_INPUT,
        ),
        (
            VeMeetingPass {
                max_turn_seconds: f64::INFINITY,
                ..PASS
            },
            VE_STATUS_INVALID_INPUT,
        ),
        (
            VeMeetingPass {
                tag: VE_MEETING_PASS_REPAIR_SEAMS,
                segments: &raw const reversed,
                segment_count: 1,
                ..PASS
            },
            VE_STATUS_INVALID_INPUT,
        ),
    ] {
        let (status, pass, batch) = create_pass(&request);
        assert_eq!((status, pass), (expected, 0));
        assert!(batch.effects().is_empty());
    }
}
