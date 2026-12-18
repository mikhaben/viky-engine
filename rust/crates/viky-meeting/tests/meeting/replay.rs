use std::collections::BTreeSet;

use viky_meeting::{
    Call, Completion, Effect, Input, MeetingConfig, MeetingState, ReplayRequest, Request, Source,
    code,
};

use crate::support::{
    Meeting, Microphone, SECOND, System, WINDOW, deferred, failure_codes, live, provider_failure,
    requests, returned, settled, states, summary, timer,
};

const SYSTEM_SAMPLES: u64 = 496_000;
const MICROPHONE_SAMPLES: u64 = 488_000;

fn reads(effects: &[Effect]) -> Vec<(Source, u64, u64)> {
    requests(effects)
        .into_iter()
        .filter_map(|request| match request {
            Request::ReadArchive {
                source,
                start_sample,
                sample_count,
            } => Some((source, start_sample, sample_count)),
            _ => None,
        })
        .collect()
}

fn begin_source(meeting: &mut Meeting, source: Source, samples: u64) -> Vec<Effect> {
    meeting.inspect(source, samples);
    meeting.prepare(source)
}

fn decode(
    meeting: &mut Meeting,
    source: Source,
    window: u64,
    count: usize,
    text: &str,
) -> Vec<Effect> {
    let read = meeting.read(source, window * WINDOW, count);
    assert!(
        requests(&read)
            .iter()
            .any(|request| matches!(request, Request::DecodeWindow { .. }))
    );
    meeting.finish_window(source, window, text)
}

#[test]
fn saved_audio_is_decoded_window_by_window_with_a_true_short_tail() {
    let mut meeting = Meeting::new(deferred());
    meeting.replay(&[System, Microphone]);
    let mut effects = begin_source(&mut meeting, System, SYSTEM_SAMPLES);
    effects.extend(decode(&mut meeting, System, 0, 480_000, "system zero"));
    effects.extend(decode(&mut meeting, System, 1, 16_000, "system one"));
    effects.extend(begin_source(&mut meeting, Microphone, MICROPHONE_SAMPLES));
    effects.extend(decode(&mut meeting, Microphone, 0, 480_000, "mic zero"));
    let finished = decode(&mut meeting, Microphone, 1, 8_000, "mic one");
    effects.extend(finished.clone());

    assert_eq!(
        reads(&effects),
        [
            (System, 0, 480_000),
            (System, 480_000, 16_000),
            (Microphone, 0, 480_000),
            (Microphone, 480_000, 8_000),
        ]
    );
    assert_eq!(returned(&finished), Some((Call::Replay, Ok(()))));
    let result = settled(&finished).unwrap();
    assert_eq!(result.state, MeetingState::Completed);
    assert_eq!(result.duration_seconds, 31.0);
    assert_eq!(
        result.raw_segments.iter().map(summary).collect::<Vec<_>>(),
        [
            (Microphone, 0.0, 30.0, "mic zero".to_owned()),
            (System, 0.0, 30.0, "system zero".to_owned()),
            (Microphone, 30.0, 30.5, "mic one".to_owned()),
            (System, 30.0, 31.0, "system one".to_owned()),
        ]
    );
    assert!(result.lane_outcomes.is_empty());
}

#[test]
fn an_archive_that_comes_up_short_keeps_earlier_windows_and_the_other_lane() {
    let mut meeting = Meeting::new(deferred());
    meeting.replay(&[System, Microphone]);
    begin_source(&mut meeting, System, SYSTEM_SAMPLES);
    decode(&mut meeting, System, 0, 480_000, "system zero");
    let short = meeting.read(System, WINDOW, 0);
    assert_eq!(
        failure_codes(&short),
        [(System, code::DEFERRED_SHORT_READ.to_owned())]
    );
    assert!(requests(&short).contains(&Request::InspectArchive { source: Microphone }));
    begin_source(&mut meeting, Microphone, 8_000);
    let result = settled(&decode(&mut meeting, Microphone, 0, 8_000, "mic zero")).unwrap();
    assert_eq!(result.state, MeetingState::Partial);
    assert_eq!(result.raw_segments.len(), 2);
    assert_eq!(result.source_failures.len(), 1);
}

#[test]
fn a_hung_decode_is_cancelled_and_the_next_lane_still_runs() {
    let mut meeting = Meeting::new(deferred());
    meeting.replay(&[System, Microphone]);
    begin_source(&mut meeting, System, 16_000);
    let deadline = timer(&meeting.read(System, 0, SECOND));
    let cut = meeting.complete(Completion::TimerFired(deadline));
    assert_eq!(
        failure_codes(&cut),
        [(System, code::DEFERRED_DEADLINE.to_owned())]
    );
    assert!(requests(&cut).contains(&Request::CancelRecognition { source: System }));
    assert!(meeting.finish_window(System, 0, "too late").is_empty());

    begin_source(&mut meeting, Microphone, 16_000);
    let result = settled(&decode(&mut meeting, Microphone, 0, SECOND, "mine")).unwrap();
    assert_eq!(result.state, MeetingState::Partial);
    assert_eq!(
        result.raw_segments.iter().map(summary).collect::<Vec<_>>(),
        [(Microphone, 0.0, 1.0, "mine".to_owned())]
    );
}

#[test]
fn a_timer_left_over_from_a_finished_step_is_ignored() {
    let mut meeting = Meeting::new(deferred());
    let stale = timer(&meeting.replay(&[System]));
    begin_source(&mut meeting, System, 16_000);
    assert!(meeting.complete(Completion::TimerFired(stale)).is_empty());
}

#[test]
fn a_cancelled_replay_returns_no_partial_transcript() {
    for interruption in [Input::Cancel, Input::Stop] {
        let mut meeting = Meeting::new(deferred());
        meeting.replay(&[System]);
        begin_source(&mut meeting, System, SYSTEM_SAMPLES);
        decode(&mut meeting, System, 0, 480_000, "system zero");
        let cancelled = meeting.send(interruption);
        assert!(requests(&cancelled).contains(&Request::CancelTake));
        assert_eq!(returned(&cancelled), Some((Call::Replay, Ok(()))));
        let result = settled(&cancelled).unwrap();
        assert_eq!(result.state, MeetingState::Cancelled);
        assert!(result.raw_segments.is_empty());
        assert!(meeting.read(System, WINDOW, 16_000).is_empty());
    }
}

#[test]
fn a_lane_without_a_recognizer_is_named_and_the_other_still_decodes() {
    let mut meeting = Meeting::new(MeetingConfig {
        microphone: None,
        ..deferred()
    });
    meeting.replay(&[System, Microphone]);
    begin_source(&mut meeting, System, 16_000);
    let finished = decode(&mut meeting, System, 0, SECOND, "theirs");
    assert_eq!(
        failure_codes(&finished),
        [(Microphone, code::REPLAY_SOURCE_UNAVAILABLE.to_owned())]
    );
    let result = settled(&finished).unwrap();
    assert_eq!(result.state, MeetingState::Partial);
    assert_eq!(result.raw_segments.len(), 1);
}

#[test]
fn a_streaming_replay_prepares_every_lane_before_it_reads() {
    let mut meeting = Meeting::new(live());
    let begun = meeting.replay(&[System, Microphone]);
    assert_eq!(
        requests(&begun),
        [
            Request::PrepareRecognizer { source: Microphone },
            Request::PrepareRecognizer { source: System },
        ]
    );
    assert!(meeting.prepare(System).is_empty());
    let prepared = meeting.prepare(Microphone);
    assert_eq!(states(&prepared), [MeetingState::Transcribing]);
    assert!(requests(&prepared).contains(&Request::InspectArchive { source: System }));
    assert_eq!(
        reads(&meeting.inspect(System, 16_000)),
        [(System, 0, 16_000)]
    );
}

#[test]
fn a_streaming_replay_that_cannot_prepare_fails_without_text() {
    let mut meeting = Meeting::new(live());
    meeting.replay(&[System]);
    let failed = meeting.complete(Completion::RecognizerPrepared {
        source: System,
        result: Err(provider_failure("model-missing")),
    });
    assert_eq!(
        returned(&failed),
        Some((Call::Replay, Err("model-missing".to_owned())))
    );
    assert_eq!(settled(&failed).unwrap().state, MeetingState::Failed);
}

#[test]
fn a_replay_of_nothing_is_refused_and_leaves_the_session_idle() {
    let mut meeting = Meeting::new(live());
    let refused = meeting
        .try_send(Input::Replay(ReplayRequest {
            id_seed: [0; 16],
            sources: BTreeSet::new(),
        }))
        .unwrap_err();
    assert_eq!(refused.code, code::REPLAY_EMPTY);
    let idle = meeting.send(Input::Stop);
    assert_eq!(settled(&idle).unwrap().state, MeetingState::Idle);
}
