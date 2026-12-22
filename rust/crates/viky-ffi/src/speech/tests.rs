use std::collections::BTreeMap;
use std::ptr;
use std::slice;

use viky_tts::{
    AdapterId, HostTime, Input, InputKind, RequestId, SpeakMode, SpeechPolicy, SpeechQueue,
    SpeechRequest,
};

use super::abi::*;
use super::registry::Slot;
use super::*;
use crate::abi::{
    VE_FAILURE_RECOVERABLE, VE_MODULE_STT, VE_RETRYABLE_YES, VE_STATUS_POISONED,
    VE_STATUS_STALE_HANDLE, VeFailure, VeText,
};

const HEADER: &str = include_str!("../../../../../Bindings/Swift/Headers/VikySpeech.h");
static NOT_UTF8: [u8; 1] = [0xff];

const CONFIG: VeSpeechConfig = VeSpeechConfig {
    abi_revision: VE_ABI_REVISION,
    reserved: 0,
    policy: VeSpeechPolicy {
        queue_limit: 1,
        level_interval_seconds: 0.0,
    },
};

fn text(text: &'static str) -> VeText {
    VeText {
        data: text.as_ptr(),
        count: text.len() as u64,
        present: 1,
        reserved: 0,
    }
}

fn read(text: VeText) -> String {
    assert_eq!(text.present, 1);
    let count = usize::try_from(text.count).expect("the text fits in memory");
    let bytes = unsafe { slice::from_raw_parts(text.data, count) };
    String::from_utf8(bytes.to_vec()).expect("the bridge returns UTF-8")
}

fn input(tag: u32) -> VeSpeechInput {
    VeSpeechInput {
        tag,
        mode: 0,
        at_nanoseconds: 0,
        run: 0,
        adapter: 0,
        frames: 0,
        sample_rate: 0.0,
        played_seconds: 0.0,
        rms: 0.0,
        peak: 0.0,
        request: VeText::ABSENT,
        text: VeText::ABSENT,
        voice: VeText::ABSENT,
        failure: ptr::null(),
        policy: ptr::null(),
    }
}

fn speak(request: &'static str) -> VeSpeechInput {
    VeSpeechInput {
        mode: VE_SPEECH_MODE_ENQUEUE,
        adapter: 9,
        request: text(request),
        text: text("hello"),
        ..input(VE_SPEECH_INPUT_SPEAK)
    }
}

fn create(config: &VeSpeechConfig) -> (i32, u64, VeSpeechBatch) {
    let mut session = u64::MAX;
    let mut batch = VeSpeechBatch::EMPTY;
    let status = unsafe { ve_speech_create(config, &raw mut session, &raw mut batch) };
    (status, session, batch)
}

fn step<Output>(
    session: u64,
    input: &VeSpeechInput,
    inspect: impl FnOnce(&[VeSpeechEffect]) -> Output,
) -> (i32, Output) {
    let mut batch = VeSpeechBatch::EMPTY;
    let status = unsafe { ve_speech_step(session, input, &raw mut batch) };
    let output = inspect(effects(&batch));
    unsafe {
        ve_speech_release(&raw mut batch);
        ve_speech_release(&raw mut batch);
    }
    (status, output)
}

fn effects(batch: &VeSpeechBatch) -> &[VeSpeechEffect] {
    if batch.count == 0 {
        return &[];
    }
    let count = usize::try_from(batch.count).expect("the batch fits in memory");
    unsafe { slice::from_raw_parts(batch.effects, count) }
}

fn tags(effects: &[VeSpeechEffect]) -> Vec<(u32, u32)> {
    effects
        .iter()
        .map(|effect| {
            (
                effect.tag,
                unsafe { effect.event.as_ref() }.map_or(0, |event| event.tag),
            )
        })
        .collect()
}

#[test]
fn header_constants_match_rust() {
    let header: BTreeMap<String, u32> = HEADER
        .lines()
        .filter_map(|line| {
            let mut parts = line.strip_prefix("#define ")?.split_whitespace();
            let name = parts.next()?;
            let value = parts.next()?.strip_suffix('u')?.parse().ok()?;
            Some((name.to_owned(), value))
        })
        .collect();
    let rust: BTreeMap<String, u32> = SPEECH_CONSTANTS
        .iter()
        .map(|(name, value)| ((*name).to_owned(), *value))
        .collect();
    assert_eq!(header, rust);
}

#[test]
fn header_layouts_match_rust() {
    macro_rules! layouts {
        ($($record:ident),+ $(,)?) => {
            BTreeMap::from([$((
                stringify!($record).to_owned(),
                (size_of::<$record>(), align_of::<$record>()),
            )),+])
        };
    }
    let rust = layouts![
        VeSpeechPolicy,
        VeSpeechConfig,
        VeSpeechInput,
        VeSpeechEvent,
        VeSpeechEffect,
        VeSpeechBatch,
        VeSpeechSelection,
        VeSpeechCall,
        VeSpeechAudio,
    ];
    let header: BTreeMap<String, (usize, usize)> = HEADER
        .lines()
        .filter_map(|line| {
            let arguments = line.strip_prefix("VE_LAYOUT(")?.strip_suffix(");")?;
            let mut parts = arguments.split(", ");
            Some((
                parts.next()?.to_owned(),
                (parts.next()?.parse().ok()?, parts.next()?.parse().ok()?),
            ))
        })
        .collect();
    assert_eq!(header, rust);
}

#[test]
fn a_request_and_its_failure_cross_the_boundary_intact() {
    let (status, session, _) = create(&CONFIG);
    assert_eq!(status, VE_STATUS_OK);
    let (status, _) = step(session, &speak("a"), |effects| {
        assert_eq!(
            tags(effects),
            [
                (VE_SPEECH_EFFECT_EMIT, VE_SPEECH_EVENT_SCHEDULED),
                (VE_SPEECH_EFFECT_EMIT, VE_SPEECH_EVENT_SPEAKING_CHANGED),
                (VE_SPEECH_EFFECT_EMIT, VE_SPEECH_EVENT_STARTED),
                (VE_SPEECH_EFFECT_BEGIN_SYNTHESIS, 0),
            ]
        );
        assert_eq!((effects[3].run, effects[3].adapter), (1, 9));
        assert_eq!(read(effects[3].request), "a");
        assert_eq!(read(effects[3].text), "hello");
        assert_eq!(effects[3].voice.present, 0);
    });
    assert_eq!(status, VE_STATUS_OK);

    let failure = VeFailure {
        module: VE_MODULE_STT,
        kind: VE_FAILURE_RECOVERABLE,
        code: text("http-503"),
        message: text("the provider is down"),
        underlying: VeText::ABSENT,
        retry_after_seconds: 2.5,
        has_retry_after: 1,
        retryable: VE_RETRYABLE_YES,
    };
    let failed = VeSpeechInput {
        run: 1,
        failure: &raw const failure,
        ..input(VE_SPEECH_INPUT_SYNTHESIS_FAILED)
    };
    let (_, ()) = step(session, &failed, |effects| {
        let ended = unsafe { effects[0].event.as_ref() }.expect("the request ended");
        assert_eq!(ended.tag, VE_SPEECH_EVENT_ENDED);
        assert_eq!(ended.end_reason, VE_SPEECH_END_FAILED);
        assert_eq!(ended.has_first_chunk_milliseconds, 0);
        assert_eq!(ended.has_synthesis_milliseconds, 1);
        let returned = unsafe { ended.failure.as_ref() }.expect("the failure is attached");
        assert_eq!(returned.module, VE_MODULE_STT);
        assert_eq!(read(returned.code), "http-503");
        assert_eq!(returned.retry_after_seconds, 2.5);
        assert_eq!(returned.retryable, VE_RETRYABLE_YES);
    });

    assert_eq!(ve_speech_close(session), VE_STATUS_OK);
    assert_eq!(ve_speech_close(session), VE_STATUS_STALE_HANDLE);
    let (status, count) = step(session, &speak("b"), <[VeSpeechEffect]>::len);
    assert_eq!((status, count), (VE_STATUS_STALE_HANDLE, 0));
}

#[test]
fn malformed_input_changes_nothing() {
    let (_, session, _) = create(&CONFIG);
    let malformed = [
        input(0),
        input(VE_SPEECH_INPUT_FIRST_FRAME_OBSERVED + 1),
        input(VE_SPEECH_INPUT_SPEAK),
        input(VE_SPEECH_INPUT_CANCEL),
        input(VE_SPEECH_INPUT_CONFIGURE),
        input(VE_SPEECH_INPUT_SYNTHESIS_FAILED),
        VeSpeechInput {
            mode: 3,
            ..speak("a")
        },
        VeSpeechInput {
            text: VeText {
                data: NOT_UTF8.as_ptr(),
                count: 1,
                present: 1,
                reserved: 0,
            },
            ..speak("a")
        },
    ];
    for input in &malformed {
        let (status, count) = step(session, input, <[VeSpeechEffect]>::len);
        assert_eq!((status, count), (VE_STATUS_INVALID_INPUT, 0));
    }
    let (status, count) = step(session, &speak("a"), <[VeSpeechEffect]>::len);
    assert_eq!((status, count), (VE_STATUS_OK, 4));
    unsafe {
        assert_eq!(
            ve_speech_step(session, ptr::null(), ptr::null_mut()),
            VE_STATUS_INVALID_INPUT
        );
        ve_speech_release(ptr::null_mut());
    }
    ve_speech_close(session);
}

#[test]
fn a_rejected_policy_names_its_reason_at_creation_and_later() {
    let rejected = VeSpeechPolicy {
        queue_limit: 0,
        level_interval_seconds: 0.2,
    };
    let (status, session, mut batch) = create(&VeSpeechConfig {
        policy: rejected,
        ..CONFIG
    });
    assert_eq!((status, session), (VE_STATUS_POLICY_REJECTED, 0));
    assert_eq!(
        tags(effects(&batch)),
        [(VE_SPEECH_EFFECT_EMIT, VE_SPEECH_EVENT_ENGINE_ERROR)]
    );
    unsafe { ve_speech_release(&raw mut batch) };

    let (_, session, _) = create(&CONFIG);
    let configure = VeSpeechInput {
        policy: &raw const rejected,
        ..input(VE_SPEECH_INPUT_CONFIGURE)
    };
    let (status, reported) = step(session, &configure, tags);
    assert_eq!(status, VE_STATUS_POLICY_REJECTED);
    assert_eq!(
        reported,
        [(VE_SPEECH_EFFECT_EMIT, VE_SPEECH_EVENT_ENGINE_ERROR)]
    );
    ve_speech_close(session);

    let (status, _, _) = create(&VeSpeechConfig {
        abi_revision: VE_ABI_REVISION + 1,
        ..CONFIG
    });
    assert_eq!(status, VE_STATUS_INCOMPATIBLE_ABI);
}

#[test]
fn a_panic_ends_the_live_request_and_poisons_the_queue() {
    let policy = SpeechPolicy::new(1, 0.0).expect("the policy is valid");
    let mut slot = Slot::new(SpeechQueue::new(policy));
    slot.run(|queue| {
        Ok(queue.step(Input {
            at: HostTime { nanoseconds: 0 },
            kind: InputKind::Speak {
                request: SpeechRequest {
                    id: RequestId("a".to_owned()),
                    adapter: AdapterId(1),
                    text: "hello".to_owned(),
                    voice: None,
                },
                mode: SpeakMode::Enqueue,
            },
        }))
    });
    let (status, settlement) = slot.run(|_| panic!("injected by the test"));
    assert_eq!(status, VE_STATUS_POISONED);
    let mut settlement = settlement.into_raw();
    assert_eq!(
        tags(effects(&settlement)),
        [
            (VE_SPEECH_EFFECT_CANCEL_SYNTHESIS, 0),
            (VE_SPEECH_EFFECT_EMIT, VE_SPEECH_EVENT_ENDED),
            (VE_SPEECH_EFFECT_EMIT, VE_SPEECH_EVENT_ENGINE_ERROR),
            (VE_SPEECH_EFFECT_STOP_OUTPUT, 0),
            (VE_SPEECH_EFFECT_EMIT, VE_SPEECH_EVENT_SPEAKING_CHANGED),
            (VE_SPEECH_EFFECT_FINISH_EVENTS, 0),
        ]
    );
    unsafe { ve_speech_release(&raw mut settlement) };
    let (status, repeated) = slot.run(|_| Ok(Vec::new()));
    assert_eq!(status, VE_STATUS_POISONED);
    assert_eq!(repeated.into_raw().count, 0);
}

#[test]
fn a_cloud_call_crosses_the_boundary_without_a_key() {
    let selection = VeSpeechSelection {
        provider: VE_SPEECH_PROVIDER_ELEVENLABS,
        has_api_key: 1,
        model: text("eleven_v3"),
        voice: text("configured"),
        style: VeText::ABSENT,
        text: text("hello"),
        requested_voice: text("asked"),
    };
    let mut call = VeSpeechCall::EMPTY;
    let status = unsafe { ve_speech_plan(&raw const selection, &raw mut call) };
    assert_eq!(status, VE_STATUS_OK);
    assert_eq!(call.credential, VE_SPEECH_CREDENTIAL_XI_API_KEY);
    assert!(read(call.url).ends_with("/text-to-speech/asked/stream"));
    assert_eq!(
        read(call.body),
        r#"{"text":"hello","model_id":"eleven_v3"}"#
    );
    assert!(call.failure.is_null());
    unsafe {
        ve_speech_release_call(&raw mut call);
        ve_speech_release_call(&raw mut call);
    }

    let keyless = VeSpeechSelection {
        has_api_key: 0,
        ..selection
    };
    let status = unsafe { ve_speech_plan(&raw const keyless, &raw mut call) };
    assert_eq!(status, VE_STATUS_POLICY_REJECTED);
    let failure = unsafe { call.failure.as_ref() }.expect("the refusal is named");
    assert_eq!(read(failure.code), viky_tts::code::MISSING_API_KEY);
    unsafe { ve_speech_release_call(&raw mut call) };
}

#[test]
fn response_audio_crosses_the_boundary_in_each_form() {
    let read_response = |provider, response: &[u8]| {
        let mut audio = VeSpeechAudio::EMPTY;
        let count = response.len() as u64;
        let status =
            unsafe { ve_speech_read_audio(provider, response.as_ptr(), count, &raw mut audio) };
        (status, audio)
    };

    let (status, mut audio) = read_response(VE_SPEECH_PROVIDER_OPENAI, b"ID3");
    assert_eq!(status, VE_STATUS_OK);
    assert_eq!(audio.kind, VE_SPEECH_AUDIO_RESPONSE_BODY);
    assert_eq!(read(audio.file_extension), "mp3");
    unsafe { ve_speech_release_audio(&raw mut audio) };

    let headerless = br#"{"output_audio":{"data":"/38="}}"#;
    let (_, mut audio) = read_response(VE_SPEECH_PROVIDER_GOOGLE, headerless);
    assert_eq!(audio.kind, VE_SPEECH_AUDIO_SAMPLES);
    assert_eq!((audio.samples.count, audio.sample_rate), (1, 24_000.0));
    assert_eq!(unsafe { *audio.samples.data }, 1.0);
    unsafe { ve_speech_release_audio(&raw mut audio) };

    let contained = br#"{"output_audio":{"data":"Zm9v","mime_type":"audio/wav"}}"#;
    let (_, mut audio) = read_response(VE_SPEECH_PROVIDER_GOOGLE, contained);
    assert_eq!(audio.kind, VE_SPEECH_AUDIO_CONTAINER);
    assert_eq!(unsafe { slice::from_raw_parts(audio.bytes, 3) }, b"foo");
    unsafe { ve_speech_release_audio(&raw mut audio) };

    let (status, mut audio) = read_response(VE_SPEECH_PROVIDER_GOOGLE, b"{}");
    assert_eq!(status, VE_STATUS_POLICY_REJECTED);
    assert!(!audio.failure.is_null());
    unsafe { ve_speech_release_audio(&raw mut audio) };

    let (status, _) = read_response(0, b"");
    assert_eq!(status, VE_STATUS_INVALID_INPUT);
}
