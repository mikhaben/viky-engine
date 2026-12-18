#![forbid(unsafe_code)]

use viky_stt::{
    Completion, CredentialHeader, JoinStyle, RealtimeEffect, RealtimeTake, RealtimeTakeOptions,
    TranscriptState, code,
};

const EMPTY_COMMIT: &str = r#"{"type":"error","error":{"code":"input_audio_buffer_commit_empty"}}"#;
const TURN_DETECTION_OFF: &str = r#"{"type":"session.updated","session":{"type":"transcription","audio":{"input":{"turn_detection":null}}}}"#;
const TURN_DETECTION_ON: &str = r#"{"type":"session.updated","session":{"type":"transcription","audio":{"input":{"turn_detection":{"type":"server_vad"}}}}}"#;

fn options() -> RealtimeTakeOptions {
    RealtimeTakeOptions {
        model: "gpt-transcribe".to_owned(),
        language: None,
        credential_available: true,
        join: JoinStyle::SingleSpace,
    }
}

fn streaming() -> RealtimeTake {
    streaming_with("gpt-transcribe")
}

fn streaming_with(model: &str) -> RealtimeTake {
    let (mut take, _) = RealtimeTake::start(RealtimeTakeOptions {
        model: model.to_owned(),
        ..options()
    })
    .expect("the options are complete");
    assert_eq!(
        take.on_text_frame(r#"{"type":"session.updated"}"#),
        [RealtimeEffect::StartAudio]
    );
    take
}

fn opening_frame(model: &str, language: Option<&str>) -> String {
    let (_, effects) = RealtimeTake::start(RealtimeTakeOptions {
        model: model.to_owned(),
        language: language.map(str::to_owned),
        ..options()
    })
    .expect("the options are complete");
    match effects.as_slice() {
        [RealtimeEffect::Open { .. }, RealtimeEffect::SendText(frame)] => frame.clone(),
        _ => panic!("a take opens its connection and describes its session: {effects:?}"),
    }
}

fn completed(item: &str, transcript: &str) -> String {
    format!(
        r#"{{"type":"conversation.item.input_audio_transcription.completed","item_id":"{item}","transcript":"{transcript}"}}"#
    )
}

fn delta(item: &str, delta: &str) -> String {
    format!(
        r#"{{"type":"conversation.item.input_audio_transcription.delta","item_id":"{item}","delta":"{delta}"}}"#
    )
}

fn committed(item: &str) -> String {
    format!(r#"{{"type":"input_audio_buffer.committed","item_id":"{item}"}}"#)
}

fn speech_started(item: &str) -> String {
    format!(r#"{{"type":"input_audio_buffer.speech_started","item_id":"{item}"}}"#)
}

fn speech_stopped(item: &str) -> String {
    format!(r#"{{"type":"input_audio_buffer.speech_stopped","item_id":"{item}"}}"#)
}

fn committed_after(previous: &str, item: &str) -> String {
    format!(
        r#"{{"type":"input_audio_buffer.committed","item_id":"{item}","previous_item_id":"{previous}"}}"#
    )
}

fn committed_without_predecessor(item: &str) -> String {
    format!(
        r#"{{"type":"input_audio_buffer.committed","item_id":"{item}","previous_item_id":null}}"#
    )
}

fn sends_commit(effects: &[RealtimeEffect]) -> bool {
    matches!(
        effects,
        [RealtimeEffect::SendText(frame)] if frame.contains(r#""type":"input_audio_buffer.commit""#)
    )
}

fn end_and_commit(take: &mut RealtimeTake) {
    assert!(take.end_audio().is_ok());
    assert!(sends_commit(&take.on_text_frame(TURN_DETECTION_OFF)));
}

fn ended_while_speaking() -> RealtimeTake {
    let mut take = streaming();
    take.on_text_frame(&speech_started("item-1"));
    let effects = take.end_audio().expect("the input is open");
    assert!(!sends_commit(&effects));
    take
}

fn after_commit_while_speaking(frames: &[String]) -> Vec<RealtimeEffect> {
    let mut take = ended_while_speaking();
    assert!(sends_commit(&take.on_text_frame(TURN_DETECTION_OFF)));
    let (last, earlier) = frames.split_last().expect("the provider replies to commit");
    for frame in earlier {
        let effects = take.on_text_frame(frame);
        assert_eq!(
            (final_text(&effects), failure_code(&effects)),
            (None, None),
            "{frame}"
        );
    }
    take.on_text_frame(last)
}

fn ended_before_the_automatic_commit_arrived() -> RealtimeTake {
    let mut take = streaming();
    take.on_text_frame(&speech_started("item-1"));
    end_and_commit(&mut take);
    assert!(take.on_text_frame(&speech_stopped("item-1")).is_empty());
    assert!(take.on_text_frame(&committed("item-1")).is_empty());
    take
}

fn updates(effects: &[RealtimeEffect]) -> Vec<(TranscriptState, &str)> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            RealtimeEffect::Update(transcript) => {
                Some((transcript.state, transcript.text.as_str()))
            }
            _ => None,
        })
        .collect()
}

fn final_text(effects: &[RealtimeEffect]) -> Option<&str> {
    match effects {
        [
            ..,
            RealtimeEffect::Close,
            RealtimeEffect::Finish(Completion::Transcribed(transcript)),
        ] => Some(&transcript.text),
        _ => None,
    }
}

fn failure_code(effects: &[RealtimeEffect]) -> Option<&str> {
    match effects {
        [
            ..,
            RealtimeEffect::Close,
            RealtimeEffect::Finish(Completion::Failed(failure)),
        ] => Some(&failure.code),
        _ => None,
    }
}

#[test]
fn the_session_opens_with_the_documented_transcription_frame() {
    let (_, effects) = RealtimeTake::start(RealtimeTakeOptions {
        language: Some("en".to_owned()),
        ..options()
    })
    .expect("the options are complete");
    let frame = r#"{"event_id":"viky-1","session":{"audio":{"input":{"format":{"rate":24000,"type":"audio\/pcm"},"noise_reduction":{"type":"near_field"},"transcription":{"language":"en","model":"gpt-transcribe"},"turn_detection":{"type":"server_vad"}}},"type":"transcription"},"type":"session.update"}"#;
    assert_eq!(
        effects,
        [
            RealtimeEffect::Open {
                url: "wss://api.openai.com/v1/realtime?intent=transcription",
                credential: CredentialHeader::AuthorizationBearer,
                sample_rate: 24_000.0,
            },
            RealtimeEffect::SendText(frame.to_owned()),
        ]
    );

    for model in [
        "gpt-transcribe",
        "gpt-live-transcribe",
        "gpt-realtime-whisper",
    ] {
        assert!(!opening_frame(model, None).contains("language"), "{model}");
    }
}

#[test]
fn models_without_turn_detection_open_with_it_off_and_their_own_language_field() {
    for (model, language) in [
        ("gpt-live-transcribe", r#""languages":["en"]"#),
        ("gpt-live-transcribe-2026-01-01", r#""languages":["en"]"#),
        ("gpt-realtime-whisper", r#""language":"en""#),
    ] {
        let frame = format!(
            r#"{{"event_id":"viky-1","session":{{"audio":{{"input":{{"format":{{"rate":24000,"type":"audio\/pcm"}},"noise_reduction":{{"type":"near_field"}},"transcription":{{{language},"model":"{model}"}},"turn_detection":null}}}},"type":"transcription"}},"type":"session.update"}}"#
        );
        assert_eq!(opening_frame(model, Some("en")), frame);
    }
}

#[test]
fn models_without_turn_detection_end_on_one_commit_without_changing_the_session() {
    for model in ["gpt-live-transcribe", "gpt-realtime-whisper"] {
        let mut take = streaming_with(model);
        assert!(take.append_pcm16(b"Man").is_ok());
        assert_eq!(
            take.end_audio(),
            Ok(vec![RealtimeEffect::SendText(
                r#"{"event_id":"viky-3","type":"input_audio_buffer.commit"}"#.to_owned()
            )])
        );
        assert!(take.append_pcm16(b"Man").is_err());
    }
}

#[test]
fn a_single_commit_finishes_with_its_own_item_whichever_order_it_is_reported_in() {
    let acknowledged = committed("item-1");
    let transcribed = completed("item-1", "hello");
    for [first, second] in [[&acknowledged, &transcribed], [&transcribed, &acknowledged]] {
        let mut take = streaming_with("gpt-live-transcribe");
        let effects = take.on_text_frame(&delta("item-1", "hel"));
        assert_eq!(updates(&effects), [(TranscriptState::Preview, "hel")]);
        assert!(take.end_audio().is_ok());
        assert_eq!(final_text(&take.on_text_frame(first)), None, "{first}");
        assert_eq!(
            final_text(&take.on_text_frame(second)),
            Some("hello"),
            "{second}"
        );
    }
}

#[test]
fn a_transcript_for_another_item_never_stands_in_for_the_committed_one() {
    let mut take = streaming_with("gpt-live-transcribe");
    take.on_text_frame(&completed("item-1", "hello"));
    assert!(take.end_audio().is_ok());
    let effects = take.on_text_frame(&committed("item-1"));
    assert_eq!(effects.len(), 1);
    assert_eq!(updates(&effects), [(TranscriptState::Locked, "hello")]);
    assert!(take.on_text_frame(&committed("item-2")).is_empty());
    let effects = take.on_text_frame(&completed("item-2", "world"));
    assert_eq!(final_text(&effects), Some("hello world"));
}

#[test]
fn a_single_commit_replaces_a_preview_reported_under_another_item() {
    let mut take = streaming_with("gpt-live-transcribe");
    take.on_text_frame(&delta("item-1", "hel"));
    assert!(take.end_audio().is_ok());
    assert!(take.on_text_frame(&committed("item-2")).is_empty());
    let effects = take.on_text_frame(&completed("item-2", "hello"));
    assert_eq!(final_text(&effects), Some("hello"));
}

#[test]
fn an_empty_single_commit_finishes_silence_but_fails_speech_already_previewed() {
    let mut take = streaming_with("gpt-live-transcribe");
    assert!(take.end_audio().is_ok());
    assert_eq!(final_text(&take.on_text_frame(EMPTY_COMMIT)), Some(""));

    let mut take = streaming_with("gpt-live-transcribe");
    take.on_text_frame(&delta("item-1", "hel"));
    assert!(take.end_audio().is_ok());
    let effects = take.on_text_frame(EMPTY_COMMIT);
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
}

#[test]
fn a_single_commit_still_unanswered_can_be_cancelled_or_fail() {
    let ended = || {
        let mut take = streaming_with("gpt-live-transcribe");
        assert!(take.end_audio().is_ok());
        assert_eq!(
            final_text(&take.on_text_frame(&completed("item-1", "hello"))),
            None
        );
        take
    };
    assert_eq!(
        ended().cancel(),
        [
            RealtimeEffect::Close,
            RealtimeEffect::Finish(Completion::Cancelled)
        ]
    );
    let effects = ended().on_transport_failure("reset");
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
}

#[test]
fn a_take_without_a_key_or_model_never_opens_a_connection() {
    let keyless = RealtimeTakeOptions {
        credential_available: false,
        ..options()
    };
    let unnamed = RealtimeTakeOptions {
        model: String::new(),
        ..options()
    };
    for (options, expected) in [
        (keyless, code::MISSING_API_KEY),
        (unnamed, code::MISSING_MODEL),
    ] {
        let failure = RealtimeTake::start(options).expect_err("the options are incomplete");
        assert_eq!(failure.code, expected);
    }
}

#[test]
fn audio_waits_for_the_session_and_commits_once_turn_detection_is_off() {
    let (mut take, _) = RealtimeTake::start(options()).expect("the options are complete");
    assert!(take.append_pcm16(b"Man").is_err());

    let mut take = streaming();
    assert_eq!(
        take.append_pcm16(b"Man"),
        Ok(vec![RealtimeEffect::SendText(
            r#"{"audio":"TWFu","event_id":"viky-2","type":"input_audio_buffer.append"}"#.to_owned()
        )])
    );
    assert_eq!(
        take.end_audio(),
        Ok(vec![RealtimeEffect::SendText(
            r#"{"event_id":"viky-3","session":{"audio":{"input":{"turn_detection":null}},"type":"transcription"},"type":"session.update"}"#.to_owned()
        )])
    );
    assert!(take.append_pcm16(b"Man").is_err());
    assert_eq!(
        take.on_text_frame(TURN_DETECTION_OFF),
        [RealtimeEffect::SendText(
            r#"{"event_id":"viky-4","type":"input_audio_buffer.commit"}"#.to_owned()
        )]
    );
}

#[test]
fn an_automatic_commit_without_its_stop_marker_never_finishes_the_take() {
    let automatic = [committed("item-1"), completed("item-1", "hello")];
    for confirmed_after in 1..=automatic.len() {
        let mut take = ended_while_speaking();
        for (index, frame) in automatic.iter().enumerate() {
            if index == confirmed_after {
                assert!(sends_commit(&take.on_text_frame(TURN_DETECTION_OFF)));
            }
            assert_eq!(final_text(&take.on_text_frame(frame)), None, "{frame}");
        }
        if confirmed_after == automatic.len() {
            assert!(sends_commit(&take.on_text_frame(TURN_DETECTION_OFF)));
        }
        assert!(take.on_text_frame(&committed("item-2")).is_empty());
        let effects = take.on_text_frame(&completed("item-2", "world"));
        assert_eq!(final_text(&effects), Some("hello world"));
    }
}

#[test]
fn a_commit_of_speech_still_open_when_audio_ended_fails_because_either_side_may_have_made_it() {
    let acknowledged = committed("item-1");
    let transcribed = completed("item-1", "hello");
    for frames in [
        [acknowledged.clone(), transcribed.clone()],
        [transcribed, acknowledged],
    ] {
        let effects = after_commit_while_speaking(&frames);
        assert_eq!(
            failure_code(&effects),
            Some(code::REALTIME_FAILED),
            "{frames:?}"
        );
    }
}

#[test]
fn a_commit_of_open_speech_is_kept_once_a_later_event_shows_the_provider_made_it() {
    let hello = completed("item-1", "hello");
    let world = completed("item-2", "world");
    for (frames, expected) in [
        (
            vec![
                committed("item-1"),
                committed("item-2"),
                hello.clone(),
                world.clone(),
            ],
            "hello world",
        ),
        (
            vec![
                committed("item-1"),
                speech_stopped("item-1"),
                hello.clone(),
                committed("item-2"),
                world,
            ],
            "hello world",
        ),
        (
            vec![committed("item-1"), EMPTY_COMMIT.to_owned(), hello],
            "hello",
        ),
    ] {
        let effects = after_commit_while_speaking(&frames);
        assert_eq!(final_text(&effects), Some(expected), "{frames:?}");
    }
}

#[test]
fn a_commit_under_a_new_item_finishes_only_if_open_speech_is_shown_to_be_part_of_it() {
    let transcribed = completed("item-2", "hello");
    let effects = after_commit_while_speaking(&[
        committed_without_predecessor("item-2"),
        transcribed.clone(),
    ]);
    assert_eq!(final_text(&effects), Some("hello"));

    let effects = after_commit_while_speaking(&[committed("item-2"), transcribed]);
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
}

#[test]
fn a_commit_names_the_earlier_item_after_which_open_speech_became_part_of_it() {
    let mut take = streaming();
    take.on_text_frame(&committed("item-1"));
    take.on_text_frame(&completed("item-1", "hello"));
    take.on_text_frame(&speech_started("item-2"));
    end_and_commit(&mut take);
    assert!(
        take.on_text_frame(&committed_after("item-1", "item-3"))
            .is_empty()
    );
    let effects = take.on_text_frame(&completed("item-3", "world"));
    assert_eq!(final_text(&effects), Some("hello world"));
}

#[test]
fn speech_announced_after_an_ambiguous_commit_is_never_left_out() {
    let mut take = ended_while_speaking();
    take.on_text_frame(&speech_started("item-2"));
    assert!(sends_commit(&take.on_text_frame(TURN_DETECTION_OFF)));
    take.on_text_frame(&committed("item-1"));
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!((final_text(&effects), failure_code(&effects)), (None, None));
    take.on_text_frame(&committed("item-2"));
    let effects = take.on_text_frame(&completed("item-2", "world"));
    assert_eq!(
        updates(&effects),
        [(TranscriptState::Locked, "hello world")]
    );
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
}

#[test]
fn commits_before_turn_detection_is_off_leave_the_take_failing_instead_of_final() {
    let mut take = ended_while_speaking();
    for frame in [
        committed("item-1"),
        completed("item-1", "hello"),
        committed("item-2"),
        completed("item-2", "world"),
    ] {
        assert_eq!(final_text(&take.on_text_frame(&frame)), None, "{frame}");
    }
    let effects = take.on_transport_failure("reset");
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
}

#[test]
fn a_commit_reported_late_for_an_item_already_transcribed_is_not_the_final_one() {
    let mut take = ended_while_speaking();
    take.on_text_frame(&completed("item-1", "hello"));
    assert!(sends_commit(&take.on_text_frame(TURN_DETECTION_OFF)));
    let effects = take.on_text_frame(&committed("item-1"));
    assert_eq!(effects.len(), 1);
    assert_eq!(updates(&effects), [(TranscriptState::Locked, "hello")]);

    assert!(take.on_text_frame(&committed("item-2")).is_empty());
    let effects = take.on_text_frame(&completed("item-2", "world"));
    assert_eq!(final_text(&effects), Some("hello world"));
}

#[test]
fn only_a_report_that_turn_detection_is_off_releases_the_commit() {
    let mut take = ended_while_speaking();
    assert!(sends_commit(&take.on_text_frame(TURN_DETECTION_OFF)));
    assert!(take.on_text_frame(TURN_DETECTION_OFF).is_empty());

    let preview_shape =
        r#"{"type":"transcription_session.updated","session":{"turn_detection":null}}"#;
    assert!(sends_commit(
        &ended_while_speaking().on_text_frame(preview_shape)
    ));

    let unreported = r#"{"type":"session.updated"}"#;
    let refused = r#"{"type":"error","error":{"code":"invalid_value"}}"#;
    for frame in [TURN_DETECTION_ON, unreported, refused, EMPTY_COMMIT] {
        let effects = ended_while_speaking().on_text_frame(frame);
        assert_eq!(
            failure_code(&effects),
            Some(code::REALTIME_FAILED),
            "{frame}"
        );
    }
}

#[test]
fn a_commit_of_an_item_already_previewed_fails_without_its_start_or_stop_marker() {
    let mut take = streaming();
    take.on_text_frame(&delta("item-1", "hel"));
    end_and_commit(&mut take);
    assert!(take.on_text_frame(&committed("item-1")).is_empty());
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(updates(&effects), [(TranscriptState::Locked, "hello")]);
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
}

#[test]
fn the_final_commit_waits_for_the_item_it_names_as_its_predecessor() {
    for has_announced_predecessor in [true, false] {
        let mut take = streaming();
        if has_announced_predecessor {
            take.on_text_frame(&speech_started("item-1"));
        }
        end_and_commit(&mut take);
        take.on_text_frame(&committed_after("item-1", "item-2"));
        let effects = take.on_text_frame(&completed("item-2", "world"));
        assert_eq!(updates(&effects), [(TranscriptState::Preview, "world")]);
        assert_eq!(final_text(&effects), None);
        let effects = take.on_text_frame(&completed("item-1", "hello"));
        assert_eq!(final_text(&effects), Some("hello world"));
    }
}

#[test]
fn cancelling_before_turn_detection_is_off_never_commits() {
    let mut take = ended_while_speaking();
    assert_eq!(
        take.cancel(),
        [
            RealtimeEffect::Close,
            RealtimeEffect::Finish(Completion::Cancelled)
        ]
    );
    assert!(take.on_text_frame(TURN_DETECTION_OFF).is_empty());
}

#[test]
fn deltas_preview_and_completed_items_lock_once_their_commit_orders_them() {
    let mut take = streaming();
    for (frame, expected) in [
        (delta("item-1", "he"), (TranscriptState::Preview, "he")),
        (delta("item-1", "llo"), (TranscriptState::Preview, "hello")),
        (
            completed("item-1", "hello"),
            (TranscriptState::Preview, "hello"),
        ),
        (committed("item-1"), (TranscriptState::Locked, "hello")),
        (
            completed("item-2", " world "),
            (TranscriptState::Preview, "hello world"),
        ),
        (
            committed_after("item-1", "item-2"),
            (TranscriptState::Locked, "hello world"),
        ),
    ] {
        assert_eq!(updates(&take.on_text_frame(&frame)), [expected], "{frame}");
    }
    end_and_commit(&mut take);
    assert_eq!(
        final_text(&take.on_text_frame(EMPTY_COMMIT)),
        Some("hello world")
    );
    assert!(take.on_text_frame(&delta("item-3", "late")).is_empty());
    assert!(take.cancel().is_empty());
}

#[test]
fn an_item_that_completes_early_waits_for_the_one_before_it() {
    let mut take = streaming();
    take.on_text_frame(&committed("item-1"));
    take.on_text_frame(&committed("item-2"));
    let effects = take.on_text_frame(&completed("item-2", "world"));
    assert_eq!(updates(&effects), [(TranscriptState::Preview, "world")]);
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(
        updates(&effects),
        [(TranscriptState::Locked, "hello world")]
    );
}

#[test]
fn a_predecessor_reported_late_never_reverses_the_take() {
    let hel = delta("item-1", "hel");
    let hello = completed("item-1", "hello");
    let world = completed("item-2", "world");
    let ordered = committed_after("item-1", "item-2");
    for model in ["gpt-transcribe", "gpt-live-transcribe"] {
        for frames in [
            vec![&world, &ordered, &hello],
            vec![&world, &hel, &ordered, &hello],
            vec![&world, &hello, &ordered],
        ] {
            for frames_before_end in 0..=frames.len() {
                let mut take = streaming_with(model);
                let mut effects = Vec::new();
                for frame in &frames[..frames_before_end] {
                    effects.extend(take.on_text_frame(frame));
                }
                effects.extend(take.end_audio().expect("the input is open"));
                if model == "gpt-transcribe" {
                    effects.extend(take.on_text_frame(TURN_DETECTION_OFF));
                }
                for frame in &frames[frames_before_end..] {
                    effects.extend(take.on_text_frame(frame));
                }
                if final_text(&effects).is_none() {
                    effects.extend(take.on_text_frame(EMPTY_COMMIT));
                }
                let locked: Vec<_> = updates(&effects)
                    .into_iter()
                    .filter(|(state, _)| *state == TranscriptState::Locked)
                    .collect();
                let case = format!("{model} {frames:?} ended after {frames_before_end}");
                assert_eq!(locked, [(TranscriptState::Locked, "hello world")], "{case}");
                assert_eq!(final_text(&effects), Some("hello world"), "{case}");
            }
        }
    }
}

#[test]
fn commits_reported_backwards_still_order_every_item() {
    let mut take = streaming();
    for frame in [
        completed("item-3", "again"),
        committed_after("item-2", "item-3"),
        committed_after("item-1", "item-2"),
        committed_without_predecessor("item-1"),
        completed("item-2", "world"),
    ] {
        let effects = take.on_text_frame(&frame);
        assert!(
            updates(&effects)
                .iter()
                .all(|(state, _)| *state == TranscriptState::Preview),
            "{frame}"
        );
        assert_eq!(failure_code(&effects), None, "{frame}");
    }
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(
        updates(&effects),
        [(TranscriptState::Locked, "hello world again")]
    );
}

#[test]
fn a_chain_moves_together_behind_a_predecessor_that_was_already_known() {
    let mut take = streaming();
    for frame in [
        delta("item-2", "wor"),
        completed("item-3", "again"),
        completed("item-1", "hello"),
        committed_after("item-2", "item-3"),
        committed_after("item-1", "item-2"),
        completed("item-2", "world"),
    ] {
        let effects = take.on_text_frame(&frame);
        assert!(
            updates(&effects)
                .iter()
                .all(|(state, _)| *state == TranscriptState::Preview),
            "{frame}"
        );
        assert_eq!(failure_code(&effects), None, "{frame}");
    }
    let effects = take.on_text_frame(&committed_without_predecessor("item-1"));
    assert_eq!(
        updates(&effects),
        [(TranscriptState::Locked, "hello world again")]
    );
}

#[test]
fn a_predecessor_without_its_own_commit_never_locks_ahead_of_speech_before_it() {
    let hel = delta("item-1", "hel");
    let say = completed("item-0", "say");
    let hello = completed("item-1", "hello");
    let world = completed("item-2", "world");
    let world_follows_hello = committed_after("item-1", "item-2");
    let hello_follows_say = committed_after("item-0", "item-1");
    let say_is_first = committed_without_predecessor("item-0");
    for frames in [
        vec![
            &world,
            &world_follows_hello,
            &say,
            &hello,
            &hello_follows_say,
        ],
        vec![
            &world,
            &world_follows_hello,
            &hello,
            &say,
            &hello_follows_say,
        ],
        vec![
            &world,
            &hel,
            &world_follows_hello,
            &say,
            &hello,
            &hello_follows_say,
        ],
        vec![
            &world,
            &hel,
            &world_follows_hello,
            &hello,
            &say,
            &hello_follows_say,
        ],
    ] {
        for is_first_reported in [true, false] {
            let mut take = streaming();
            for frame in &frames {
                let effects = take.on_text_frame(frame);
                assert!(
                    updates(&effects)
                        .iter()
                        .all(|(state, _)| *state == TranscriptState::Preview),
                    "{frames:?} {frame}"
                );
                assert_eq!(failure_code(&effects), None, "{frames:?} {frame}");
            }
            let mut effects = Vec::new();
            if is_first_reported {
                effects.extend(take.on_text_frame(&say_is_first));
            }
            end_and_commit(&mut take);
            effects.extend(take.on_text_frame(EMPTY_COMMIT));
            assert_eq!(
                updates(&effects),
                [(TranscriptState::Locked, "say hello world")],
                "{frames:?}"
            );
            assert_eq!(final_text(&effects), Some("say hello world"), "{frames:?}");
        }
    }
}

#[test]
fn an_ended_take_waits_for_the_commit_that_orders_speech_it_has_already_heard() {
    for model in ["gpt-transcribe", "gpt-live-transcribe"] {
        let mut take = streaming_with(model);
        assert!(take.end_audio().is_ok());
        if model == "gpt-transcribe" {
            assert!(sends_commit(&take.on_text_frame(TURN_DETECTION_OFF)));
        }
        for frame in [
            completed("item-2", "world"),
            committed_after("item-1", "item-2"),
            completed("item-0", "say"),
            completed("item-1", "hello"),
        ] {
            let effects = take.on_text_frame(&frame);
            assert_eq!(
                (final_text(&effects), failure_code(&effects)),
                (None, None),
                "{frame}"
            );
        }
        let effects = take.on_text_frame(&committed_after("item-0", "item-1"));
        assert_eq!(
            updates(&effects),
            [(TranscriptState::Locked, "say hello world")]
        );
        assert_eq!(final_text(&effects), Some("say hello world"));
    }
}

#[test]
fn conflicting_orders_fail_the_take_instead_of_rewriting_it() {
    let hello = completed("item-1", "hello");
    for frames in [
        vec![
            committed("item-1"),
            hello.clone(),
            committed_after("item-0", "item-1"),
        ],
        vec![
            committed("item-1"),
            hello.clone(),
            committed_without_predecessor("item-2"),
        ],
        vec![
            committed_after("item-1", "item-2"),
            committed_after("item-2", "item-1"),
        ],
        vec![committed_after("item-1", "item-1")],
        vec![
            committed_after("item-1", "item-2"),
            committed_after("item-1", "item-3"),
        ],
        vec![
            committed_after("item-1", "item-2"),
            committed_after("item-3", "item-2"),
        ],
        vec![
            committed_without_predecessor("item-1"),
            committed_without_predecessor("item-2"),
        ],
    ] {
        let mut take = streaming();
        let (last, earlier) = frames.split_last().expect("every case reports an order");
        for frame in earlier {
            assert_eq!(failure_code(&take.on_text_frame(frame)), None, "{frame}");
        }
        let effects = take.on_text_frame(last);
        assert!(updates(&effects).is_empty(), "{frames:?}");
        assert_eq!(
            failure_code(&effects),
            Some(code::REALTIME_FAILED),
            "{frames:?}"
        );
    }
}

#[test]
fn a_transcript_whose_commit_never_arrives_fails_instead_of_finishing() {
    let mut take = streaming();
    take.on_text_frame(&completed("item-1", "hello"));
    end_and_commit(&mut take);
    let effects = take.on_text_frame(EMPTY_COMMIT);
    assert!(updates(&effects).is_empty());
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
}

#[test]
fn the_acknowledged_commit_finishes_once_its_item_completes() {
    let mut take = streaming();
    end_and_commit(&mut take);
    assert!(take.on_text_frame(&committed("item-1")).is_empty());
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(final_text(&effects), Some("hello"));
}

#[test]
fn a_late_automatic_commit_does_not_stand_in_for_the_final_one() {
    let mut take = ended_before_the_automatic_commit_arrived();
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(effects.len(), 1);
    assert_eq!(updates(&effects), [(TranscriptState::Locked, "hello")]);

    assert!(take.on_text_frame(&committed("item-2")).is_empty());
    let effects = take.on_text_frame(&completed("item-2", "world"));
    assert_eq!(final_text(&effects), Some("hello world"));
}

#[test]
fn the_final_item_waits_for_an_automatic_commit_still_being_transcribed() {
    let mut take = ended_before_the_automatic_commit_arrived();
    take.on_text_frame(&committed("item-2"));
    let effects = take.on_text_frame(&completed("item-2", "world"));
    assert_eq!(effects.len(), 1);
    assert_eq!(updates(&effects), [(TranscriptState::Preview, "world")]);
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(final_text(&effects), Some("hello world"));
}

#[test]
fn a_late_automatic_commit_followed_by_an_empty_one_finishes_the_take() {
    let mut take = ended_before_the_automatic_commit_arrived();
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(final_text(&effects), None);
    assert_eq!(final_text(&take.on_text_frame(EMPTY_COMMIT)), Some("hello"));

    let mut take = streaming();
    take.on_text_frame(&speech_started("item-1"));
    take.on_text_frame(&speech_stopped("item-1"));
    end_and_commit(&mut take);
    assert!(take.on_text_frame(EMPTY_COMMIT).is_empty());
    assert!(take.on_text_frame(&committed("item-1")).is_empty());
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(final_text(&effects), Some("hello"));
}

#[test]
fn repeated_events_neither_finish_the_take_nor_repeat_its_text() {
    let mut take = streaming();
    take.on_text_frame(&committed("item-1"));
    take.on_text_frame(&completed("item-1", "hello"));
    end_and_commit(&mut take);
    for frame in [
        committed("item-1"),
        delta("item-1", "hello"),
        completed("item-1", "hello"),
    ] {
        assert!(take.on_text_frame(&frame).is_empty(), "{frame}");
    }

    take.on_text_frame(&committed("item-2"));
    assert!(take.on_text_frame(&committed("item-2")).is_empty());
    let effects = take.on_text_frame(&completed("item-2", "world"));
    assert_eq!(final_text(&effects), Some("hello world"));
}

#[test]
fn a_final_commit_acknowledged_after_its_transcript_finishes_the_take() {
    let mut take = streaming();
    end_and_commit(&mut take);
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(final_text(&effects), None);
    let effects = take.on_text_frame(&committed("item-1"));
    assert_eq!(final_text(&effects), Some("hello"));
}

#[test]
fn a_take_still_owed_its_final_commit_can_be_cancelled_or_fail() {
    let mut take = ended_before_the_automatic_commit_arrived();
    take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(
        take.cancel(),
        [
            RealtimeEffect::Close,
            RealtimeEffect::Finish(Completion::Cancelled)
        ]
    );
    assert!(take.on_text_frame(&committed("item-2")).is_empty());

    let mut take = ended_before_the_automatic_commit_arrived();
    take.on_text_frame(&completed("item-1", "hello"));
    let effects = take.on_transport_failure("reset");
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
}

#[test]
fn an_empty_commit_still_waits_for_speech_already_committed() {
    let mut take = streaming();
    take.on_text_frame(&committed("item-1"));
    end_and_commit(&mut take);
    assert!(take.on_text_frame(EMPTY_COMMIT).is_empty());
    let effects = take.on_text_frame(&completed("item-1", "hello"));
    assert_eq!(final_text(&effects), Some("hello"));
}

#[test]
fn an_empty_commit_fails_the_take_when_announced_speech_was_never_committed() {
    let mut take = streaming();
    take.on_text_frame(&speech_started("item-1"));
    let effects = take.on_text_frame(&completed("item-2", "world"));
    assert_eq!(updates(&effects), [(TranscriptState::Preview, "world")]);
    end_and_commit(&mut take);
    let effects = take.on_text_frame(EMPTY_COMMIT);
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
}

#[test]
fn an_empty_commit_finishes_a_take_that_heard_no_speech() {
    let mut take = streaming();
    end_and_commit(&mut take);
    assert_eq!(final_text(&take.on_text_frame(EMPTY_COMMIT)), Some(""));
}

#[test]
fn a_rejected_handshake_is_named_apart_from_a_failed_stream() {
    let rejection = r#"{"type":"error","error":{"message":"bad key sk-fake-0123456789"}}"#;
    let (mut take, _) = RealtimeTake::start(options()).expect("the options are complete");
    let effects = take.on_text_frame(rejection);
    assert_eq!(
        failure_code(&effects),
        Some(code::REALTIME_HANDSHAKE_FAILED)
    );
    assert!(!format!("{effects:?}").contains("sk-fake"));

    let without_text = r#"{"type":"conversation.item.input_audio_transcription.completed"}"#;
    let failed = r#"{"type":"conversation.item.input_audio_transcription.failed"}"#;
    for frame in [
        rejection,
        EMPTY_COMMIT,
        without_text,
        failed,
        "[]",
        "not json",
    ] {
        let effects = streaming().on_text_frame(frame);
        assert_eq!(
            failure_code(&effects),
            Some(code::REALTIME_FAILED),
            "{frame}"
        );
    }
}

#[test]
fn a_lost_connection_fails_once_and_a_cancelled_take_closes_it() {
    let mut take = streaming();
    let effects = take.on_transport_failure("reset");
    assert_eq!(failure_code(&effects), Some(code::REALTIME_FAILED));
    assert!(take.on_transport_failure("reset").is_empty());
    assert_eq!(
        streaming().cancel(),
        [
            RealtimeEffect::Close,
            RealtimeEffect::Finish(Completion::Cancelled)
        ]
    );
}
