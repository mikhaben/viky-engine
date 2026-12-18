use std::collections::BTreeMap;

use viky_meeting::{
    Call, Completion, Effect, Epoch, FailureKind, Input, MeetingSession, MeetingState, Request,
    StartRequest, TextState, code,
};

use crate::support::{
    Meeting, Microphone, ORIGIN, SECOND, System, failure_codes, live, released, requests, returned,
    settled, start_request, states, summary, timer,
};

fn both_lanes_speak(meeting: &mut Meeting) {
    meeting.capture(System, 10.0, SECOND, 0.5);
    meeting.capture(Microphone, 10.0, SECOND, 0.5);
}

#[test]
fn stop_drains_capture_then_text_then_the_archive() {
    let mut meeting = Meeting::recording(live());
    both_lanes_speak(&mut meeting);
    let stopping = meeting.send(Input::Stop);
    assert_eq!(states(&stopping), [MeetingState::Stopping]);
    assert_eq!(
        requests(&stopping),
        [
            Request::StopCapture { source: System },
            Request::StopCapture { source: Microphone },
        ]
    );
    let late = meeting.capture(System, 11.0, SECOND / 2, 0.5);
    assert_eq!(requests(&late).len(), 2);

    let drained = meeting.close_captures();
    assert_eq!(states(&drained), [MeetingState::Transcribing]);
    assert!(settled(&drained).is_none());
    assert!(
        meeting
            .finish_window(System, 0, "hello")
            .iter()
            .all(|effect| !matches!(
                effect,
                Effect::Request {
                    request: Request::CloseArchive,
                    ..
                }
            ))
    );
    let transcribed = meeting.finish_window(Microphone, 0, "hi");
    assert_eq!(requests(&transcribed).last(), Some(&Request::CloseArchive));

    let finished = meeting.close_archive(24_000, 16_000);
    assert_eq!(states(&finished), [MeetingState::Completed]);
    let result = settled(&finished).unwrap();
    assert_eq!(
        result.raw_segments.iter().map(summary).collect::<Vec<_>>(),
        [
            (Microphone, 0.0, 1.0, "hi".to_owned()),
            (System, 0.0, 1.5, "hello".to_owned()),
        ]
    );
    assert_eq!(
        result.archive_contains_frames,
        BTreeMap::from([(System, true), (Microphone, true)])
    );
    assert_eq!(settled(&meeting.send(Input::Stop)), Some(result.clone()));
    assert_eq!(settled(&meeting.send(Input::Cancel)), Some(result));
}

#[test]
fn a_hung_recognizer_is_cut_at_the_deadline_and_keeps_its_locked_text() {
    let mut meeting = Meeting::recording(live());
    both_lanes_speak(&mut meeting);
    meeting.recognize(System, 0, "kept words", TextState::Locked);
    meeting.recognize(System, 0, "kept words and a guess", TextState::Preview);
    meeting.send(Input::Stop);
    let deadline = timer(&meeting.close_captures());
    meeting.finish_window(Microphone, 0, "hi");

    let cut = meeting.complete(Completion::TimerFired(deadline));
    assert!(requests(&cut).contains(&Request::CancelRecognition { source: System }));
    assert_eq!(
        released(&cut),
        [(System, 0.0, 1.0, "kept words".to_owned())]
    );
    assert_eq!(
        failure_codes(&cut),
        [(System, code::STT_DEADLINE.to_owned())]
    );
    assert!(released(&meeting.finish_window(System, 0, "too late")).is_empty());
    let result = settled(&meeting.close_archive(16_000, 16_000)).unwrap();
    assert_eq!(result.state, MeetingState::Partial);
    assert_eq!(result.raw_segments.len(), 2);
}

#[test]
fn a_recognizer_that_ends_without_a_final_is_reported_and_keeps_locked_text() {
    let mut meeting = Meeting::recording(live());
    both_lanes_speak(&mut meeting);
    meeting.recognize(System, 0, "kept words", TextState::Locked);
    let ended = meeting.end_recognition(System, 0, None);
    assert_eq!(
        released(&ended),
        [(System, 0.0, 1.0, "kept words".to_owned())]
    );
    assert_eq!(failure_codes(&ended), [(System, code::NO_FINAL.to_owned())]);
}

#[test]
fn a_lane_without_sound_is_never_reported_as_a_clean_recording() {
    for (frames, expected) in [(SECOND, code::SOURCE_SILENT), (0, code::NO_AUDIO_FRAMES)] {
        let mut meeting = Meeting::recording(live());
        meeting.capture(System, 10.0, SECOND, 0.5);
        if frames > 0 {
            meeting.capture(Microphone, 10.0, frames, 0.0);
        }
        meeting.send(Input::Stop);
        meeting.close_captures();
        meeting.finish_window(System, 0, "hello");
        meeting.finish_window(Microphone, 0, "");
        let finished = meeting.close_archive(16_000, frames as u64);
        assert_eq!(
            failure_codes(&finished),
            [(Microphone, expected.to_owned())]
        );
        assert_eq!(settled(&finished).unwrap().state, MeetingState::Partial);
    }
}

#[test]
fn cancelling_a_start_returns_at_once_and_releases_capture_that_opens_late() {
    let mut meeting = Meeting::new(live());
    meeting.start(start_request());
    meeting.prepare(System);
    meeting.prepare(Microphone);
    let cancelled = meeting.send(Input::Cancel);
    assert_eq!(
        returned(&cancelled),
        Some((Call::Start, Err(code::START_CANCELLED.to_owned())))
    );
    let late = meeting.open_capture(System);
    assert_eq!(requests(&late), [Request::StopCapture { source: System }]);
    meeting.complete(Completion::CaptureStopped { source: System });
    let finished = meeting.close_archive(0, 0);
    assert_eq!(settled(&finished).unwrap().state, MeetingState::Cancelled);
    assert_eq!(returned(&finished), None);
}

#[test]
fn capture_left_over_from_one_take_never_closes_the_next_takes_input() {
    let mut meeting = Meeting::new(live());
    meeting.start(start_request());
    meeting.prepare(System);
    meeting.prepare(Microphone);
    let first_take = meeting.epoch;
    meeting.send(Input::Cancel);
    meeting.complete(Completion::CaptureStopped { source: System });
    meeting.close_archive(0, 0);
    let late_open = |meeting: &mut Meeting| {
        meeting.send(Input::Completion {
            epoch: first_take,
            completion: Completion::CaptureStarted {
                source: System,
                result: Ok(()),
            },
        })
    };
    assert_eq!(
        late_open(&mut meeting),
        [Effect::Request {
            epoch: first_take,
            request: Request::StopCapture { source: System },
        }]
    );
    meeting.start(start_request());
    assert_eq!(meeting.epoch, Epoch(2));
    meeting.prepare(System);
    meeting.prepare(Microphone);
    assert!(late_open(&mut meeting).is_empty());
}

#[test]
fn cancelling_a_recording_keeps_text_already_released() {
    let mut meeting = Meeting::recording(live());
    both_lanes_speak(&mut meeting);
    meeting.finish_window(System, 0, "already said");
    let cancelled = meeting.send(Input::Cancel);
    assert_eq!(requests(&cancelled)[0], Request::CancelTake);
    assert!(released(&meeting.finish_window(Microphone, 0, "ignored")).is_empty());
    meeting.close_captures();
    let result = settled(&meeting.close_archive(16_000, 16_000)).unwrap();
    assert_eq!(result.state, MeetingState::Cancelled);
    assert_eq!(
        result.raw_segments.iter().map(summary).collect::<Vec<_>>(),
        [(System, 0.0, 1.0, "already said".to_owned())]
    );
}

#[test]
fn stopping_the_archive_keeps_a_live_meeting_transcribing() {
    let mut meeting = Meeting::recording(live());
    meeting.capture(System, 10.0, SECOND, 0.5);
    assert_eq!(
        requests(&meeting.send(Input::StopArchiving)),
        [Request::CloseArchive]
    );
    assert!(requests(&meeting.send(Input::StopArchiving)).is_empty());
    let captured = requests(&meeting.capture(System, 11.0, SECOND, 0.5));
    assert!(matches!(
        captured.as_slice(),
        [Request::FeedRecognition { .. }]
    ));
}

#[test]
fn a_meeting_without_an_archive_never_asks_for_one() {
    let mut meeting = Meeting::new(live());
    meeting.start(StartRequest {
        archives_audio: false,
        ..start_request()
    });
    meeting.prepare(System);
    let mut effects = meeting.prepare(Microphone);
    effects.extend(meeting.open_capture(System));
    effects.extend(meeting.open_capture(Microphone));
    effects.extend(meeting.capture(System, 10.0, SECOND, 0.5));
    effects.extend(meeting.capture(Microphone, 10.0, SECOND, 0.5));
    effects.extend(meeting.send(Input::Stop));
    effects.extend(meeting.close_captures());
    effects.extend(meeting.finish_window(System, 0, "hello"));
    effects.extend(meeting.finish_window(Microphone, 0, "hi"));
    assert!(!requests(&effects).iter().any(|request| matches!(
        request,
        Request::OpenArchive | Request::AppendArchive { .. } | Request::CloseArchive
    )));
    assert_eq!(settled(&effects).unwrap().state, MeetingState::Completed);
}

#[test]
fn a_poisoned_session_settles_the_waiting_start_exactly_once() {
    let mut session = MeetingSession::new(live()).unwrap();
    assert!(session.ledger().settle_after_panic().is_empty());
    session.step(ORIGIN, Input::Start(start_request())).unwrap();
    let effects = session.ledger().settle_after_panic();
    assert_eq!(states(&effects), [MeetingState::Failed]);
    assert_eq!(
        returned(&effects),
        Some((Call::Start, Err(code::POISONED.to_owned())))
    );
    let result = settled(&effects).unwrap();
    assert_eq!(result.source_failures[&System].kind, FailureKind::Fatal);
}
