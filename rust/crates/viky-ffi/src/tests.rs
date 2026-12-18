use std::ptr;

use viky_core::{
    Capabilities, EngineFailure, HostTime, Input, InputKind, ModuleKind, Session, SessionPolicy,
    Transcript, TranscriptSegment, TranscriptState, TurnId, TurnOrigin, TurnTiming, WordTiming,
};

use crate::abi::*;
use crate::encode::OwnedBatch;
use crate::registry::{Refusal, Slot};
use crate::{decode, ve_abi, ve_close, ve_create, ve_release, ve_step};

const POLICY: VePolicy = VePolicy {
    min_take_seconds: 0.3,
    max_take_seconds: 300.0,
    stt_timeout_seconds: 120.0,
    stt_timeout_audio_span_seconds: 0.0,
    level_event_interval: 0.2,
    stall_report_seconds: 0.0,
    speech_queue_limit: 16,
    silence_floor_dbfs: -45.0,
    sanitize_spoken_text: 0,
    retain_take_audio: 1,
    reserved: 0,
};

const CONFIG: VeConfig = VeConfig {
    abi_revision: VE_ABI_REVISION,
    capabilities: VE_CAPABILITY_AUDIO_INPUT,
    policy: POLICY,
};

fn input(tag: u32) -> VeInput {
    VeInput {
        tag,
        origin: 0,
        transcribe: 0,
        reason: 0,
        at_nanoseconds: 0,
        operation: 0,
        samples: VeSamples {
            data: ptr::null(),
            count: 0,
        },
        policy: ptr::null(),
        failure: ptr::null(),
        transcript: ptr::null(),
        device_event: ptr::null(),
    }
}

fn create(config: &VeConfig) -> (i32, u64, VeBatch) {
    let mut session = u64::MAX;
    let mut batch = VeBatch::EMPTY;
    let status = unsafe { ve_create(config, &raw mut session, &raw mut batch) };
    (status, session, batch)
}

fn step(session: u64, input: &VeInput) -> (i32, Vec<VeEffect>) {
    let mut batch = VeBatch::EMPTY;
    let status = unsafe { ve_step(session, input, &raw mut batch) };
    let effects = effects(&batch).to_vec();
    unsafe {
        ve_release(&raw mut batch);
        ve_release(&raw mut batch);
    }
    (status, effects)
}

fn effects(batch: &VeBatch) -> &[VeEffect] {
    if batch.count == 0 {
        return &[];
    }
    let count = usize::try_from(batch.count).unwrap();
    unsafe { std::slice::from_raw_parts(batch.effects, count) }
}

fn tags(effects: &[VeEffect]) -> Vec<u32> {
    effects.iter().map(|effect| effect.tag).collect()
}

#[test]
fn a_capture_turn_crosses_the_boundary_and_the_handle_is_never_reused() {
    assert_eq!(ve_abi(), VE_ABI_REVISION);
    let (status, session, _) = create(&CONFIG);
    assert_eq!(status, VE_STATUS_OK);

    let (_, started) = step(
        session,
        &VeInput {
            origin: VE_ORIGIN_HUMAN,
            ..input(VE_INPUT_START_TURN)
        },
    );
    let capture = started
        .iter()
        .find(|effect| effect.tag == VE_EFFECT_START_CAPTURE)
        .unwrap()
        .operation;
    let samples = vec![0.5_f32; 16_000];
    let (_, admitted) = step(
        session,
        &VeInput {
            operation: capture,
            samples: VeSamples {
                data: samples.as_ptr(),
                count: 16_000,
            },
            ..input(VE_INPUT_AUDIO)
        },
    );
    assert_eq!(admitted[0].tag, VE_EFFECT_ADMIT_AUDIO);
    assert_eq!(admitted[0].admission, VE_ADMIT_TO_TAKE);
    let (_, stopped) = step(session, &input(VE_INPUT_STOP_TURN));
    assert_eq!(
        tags(&stopped),
        [
            VE_EFFECT_STOP_CAPTURE,
            VE_EFFECT_CANCEL_TIMER,
            VE_EFFECT_RETAIN_TAKE,
            VE_EFFECT_EMIT,
            VE_EFFECT_EMIT,
        ]
    );

    assert_eq!(step(session, &input(VE_INPUT_SHUTDOWN)).0, VE_STATUS_OK);
    assert_eq!(
        step(session, &input(VE_INPUT_STOP_TURN)).0,
        VE_STATUS_CLOSED
    );
    assert_eq!(ve_close(session), VE_STATUS_OK);
    assert_eq!(ve_close(session), VE_STATUS_STALE_HANDLE);
    assert_eq!(
        step(session, &input(VE_INPUT_SHUTDOWN)).0,
        VE_STATUS_STALE_HANDLE
    );
    let (_, successor, _) = create(&CONFIG);
    assert_ne!(successor, session);
    assert_eq!(ve_close(successor), VE_STATUS_OK);
}

#[test]
fn creation_refuses_an_unknown_abi_capability_or_policy() {
    for (config, expected) in [
        (
            VeConfig {
                abi_revision: VE_ABI_REVISION + 1,
                ..CONFIG
            },
            VE_STATUS_INCOMPATIBLE_ABI,
        ),
        (
            VeConfig {
                abi_revision: VE_ABI_REVISION - 1,
                capabilities: 32,
                ..CONFIG
            },
            VE_STATUS_INCOMPATIBLE_ABI,
        ),
        (
            VeConfig {
                capabilities: 32,
                ..CONFIG
            },
            VE_STATUS_INVALID_INPUT,
        ),
        (
            VeConfig {
                policy: VePolicy {
                    retain_take_audio: 2,
                    ..POLICY
                },
                ..CONFIG
            },
            VE_STATUS_INVALID_INPUT,
        ),
        (
            VeConfig {
                policy: VePolicy {
                    max_take_seconds: f64::INFINITY,
                    ..POLICY
                },
                ..CONFIG
            },
            VE_STATUS_POLICY_REJECTED,
        ),
    ] {
        let (status, session, mut batch) = create(&config);
        assert_eq!((status, session), (expected, 0));
        let explained = u64::from(expected == VE_STATUS_POLICY_REJECTED);
        assert_eq!(batch.count, explained);
        unsafe { ve_release(&raw mut batch) };
    }
}

#[test]
fn speech_is_granted_and_its_fatal_failure_ends_the_session_across_the_boundary() {
    let (_, session, _) = create(&VeConfig {
        capabilities: VE_CAPABILITY_TTS | VE_CAPABILITY_AUDIO_OUTPUT,
        ..CONFIG
    });
    let (_, granted) = step(session, &input(VE_INPUT_SPEAK));
    assert_eq!(tags(&granted), [VE_EFFECT_USE_SPEECH]);
    assert_eq!(
        step(session, &input(VE_INPUT_SPEECH_FAILED)).0,
        VE_STATUS_INVALID_INPUT
    );

    let text = |value: &'static str| VeText {
        data: value.as_ptr(),
        count: value.len() as u64,
        present: 1,
        reserved: 0,
    };
    let failure = VeFailure {
        module: VE_MODULE_TTS,
        kind: VE_FAILURE_FATAL,
        code: text("voice-dead"),
        message: text("the voice cannot be rebuilt"),
        underlying: VeText::ABSENT,
        retry_after_seconds: 0.0,
        has_retry_after: 0,
        retryable: VE_RETRYABLE_UNCLASSIFIED,
    };
    let (status, failed) = step(
        session,
        &VeInput {
            failure: &raw const failure,
            ..input(VE_INPUT_SPEECH_FAILED)
        },
    );
    assert_eq!(status, VE_STATUS_OK);
    assert_eq!(
        tags(&failed),
        [
            VE_EFFECT_EMIT,
            VE_EFFECT_EMIT,
            VE_EFFECT_RELEASE_MODULES,
            VE_EFFECT_FINISH_EVENTS,
        ]
    );
    assert_eq!(step(session, &input(VE_INPUT_SPEAK)).0, VE_STATUS_CLOSED);
    assert_eq!(ve_close(session), VE_STATUS_OK);
}

#[test]
fn malformed_spans_are_refused_without_moving_the_session() {
    let (_, session, _) = create(&CONFIG);
    let sample = 0.5_f32;
    let misaligned = (&raw const sample).cast::<u8>().wrapping_add(1).cast();
    for samples in [
        VeSamples {
            data: ptr::null(),
            count: 1,
        },
        VeSamples {
            data: misaligned,
            count: 1,
        },
        VeSamples {
            data: &raw const sample,
            count: u64::MAX,
        },
    ] {
        let malformed = VeInput {
            samples,
            ..input(VE_INPUT_AUDIO)
        };
        assert_eq!(step(session, &malformed).0, VE_STATUS_INVALID_INPUT);
    }

    let invalid_utf8 = [0xFF_u8];
    let text = VeText {
        data: invalid_utf8.as_ptr(),
        count: 1,
        present: 1,
        reserved: 0,
    };
    let failure = VeFailure {
        module: VE_MODULE_STT,
        kind: VE_FAILURE_RECOVERABLE,
        code: text,
        message: text,
        underlying: VeText::ABSENT,
        retry_after_seconds: 0.0,
        has_retry_after: 0,
        retryable: VE_RETRYABLE_UNCLASSIFIED,
    };
    for malformed in [
        VeInput {
            failure: &raw const failure,
            ..input(VE_INPUT_STT_FAILED)
        },
        input(VE_INPUT_STT_FAILED),
        input(VE_INPUT_CONFIGURE),
        input(0),
        VeInput {
            origin: 9,
            ..input(VE_INPUT_START_TURN)
        },
    ] {
        assert_eq!(step(session, &malformed).0, VE_STATUS_INVALID_INPUT);
    }

    let (status, started) = step(
        session,
        &VeInput {
            origin: VE_ORIGIN_HUMAN,
            ..input(VE_INPUT_START_TURN)
        },
    );
    assert_eq!(status, VE_STATUS_OK);
    assert!(tags(&started).contains(&VE_EFFECT_START_CAPTURE));
    assert_eq!(ve_close(session), VE_STATUS_OK);
}

#[test]
fn null_arguments_are_refused() {
    let mut batch = VeBatch::EMPTY;
    let mut session = 0;
    unsafe {
        assert_eq!(
            ve_create(ptr::null(), &raw mut session, &raw mut batch),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(
            ve_step(1, ptr::null(), &raw mut batch),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(
            ve_step(1, &input(VE_INPUT_SHUTDOWN), ptr::null_mut()),
            VE_STATUS_INVALID_INPUT
        );
        ve_release(ptr::null_mut());
    }
}

#[test]
fn a_panic_is_contained_settles_once_and_poisons_the_session() {
    let capabilities = Capabilities {
        audio_input: true,
        ..Capabilities::default()
    };
    let session = Session::new(
        capabilities,
        SessionPolicy {
            retain_take_audio: true,
            ..SessionPolicy::default()
        },
    )
    .unwrap();
    let mut slot = Slot::new(session);
    let start = |session: &mut Session| {
        session
            .step(Input {
                at: HostTime { nanoseconds: 0 },
                kind: InputKind::StartTurn {
                    origin: TurnOrigin::Human,
                    transcribe: false,
                },
            })
            .map_err(|_| Refusal::Closed)
    };
    assert_eq!(slot.run(start).0, VE_STATUS_OK);

    let (status, settlement) = slot.run(|_| panic!("synthetic reducer panic"));
    assert_eq!(status, VE_STATUS_POISONED);
    let settlement = settlement.into_raw();
    assert_eq!(
        tags(effects(&settlement)),
        [
            VE_EFFECT_RETAIN_TAKE,
            VE_EFFECT_EMIT,
            VE_EFFECT_EMIT,
            VE_EFFECT_EMIT,
            VE_EFFECT_RELEASE_MODULES,
            VE_EFFECT_FINISH_EVENTS,
        ]
    );
    let failed = unsafe { &*effects(&settlement)[1].event };
    assert_eq!((failed.tag, failed.turn), (VE_EVENT_TURN_FAILED, 1));
    unsafe { OwnedBatch::release(settlement) };

    let (status, repeated) = slot.run(start);
    assert_eq!(status, VE_STATUS_POISONED);
    assert_eq!(repeated.into_raw().count, 0);
}

#[test]
fn a_full_transcript_survives_the_round_trip() {
    let expected = Transcript {
        text: "ciao 👋".to_owned(),
        state: TranscriptState::Final,
        language: Some("it".to_owned()),
        confidence: Some(0.25),
        words: Some(vec![WordTiming {
            word: "ciao".to_owned(),
            start: 0.5,
            end: 0.75,
        }]),
        segments: Some(vec![
            TranscriptSegment {
                index: 0,
                start: 0.0,
                end: 1.0,
                text: String::new(),
                failure: Some(EngineFailure {
                    underlying: Some("socket".to_owned()),
                    retry_after_seconds: Some(2.5),
                    retryable: Some(false),
                    ..EngineFailure::recoverable(ModuleKind::Stt, "http-429", "busy")
                }),
                skipped_silent: false,
            },
            TranscriptSegment {
                index: 1,
                start: 1.0,
                end: 2.0,
                text: String::new(),
                failure: None,
                skipped_silent: true,
            },
        ]),
    };
    let batch = OwnedBatch::encode(vec![viky_core::Effect::Emit(
        viky_core::EngineEvent::TurnCompleted {
            turn: TurnId(1),
            transcript: expected.clone(),
            timing: TurnTiming::default(),
        },
    )])
    .into_raw();
    let transcript = unsafe { (*effects(&batch)[0].event).transcript };
    let decoded = unsafe {
        decode::input(&VeInput {
            transcript,
            ..input(VE_INPUT_STT_RESULT)
        })
    }
    .unwrap();
    let InputKind::SttResult { transcript, .. } = decoded.kind else {
        panic!("the tag selects a transcription result");
    };
    assert_eq!(transcript, expected);
    unsafe { OwnedBatch::release(batch) };
}
