use viky_meeting::{
    Call, Completion, DeviceSelection, Event, Input, LaneOutcome, MeetingState, Request,
    SourceState, WindowIndex, code,
};

use crate::support::{
    Meeting, Microphone, SECOND, System, events, failure_codes, live, provider_failure, released,
    requests, returned, settled, start_request, states,
};

fn windows_touched(effects: &[viky_meeting::Effect]) -> Vec<(&'static str, u64, usize)> {
    requests(effects)
        .into_iter()
        .filter_map(|request| match request {
            Request::OpenRecognition { window, .. } => Some(("open", window.0, 0)),
            Request::FeedRecognition {
                window, samples, ..
            } => Some(("feed", window.0, samples.len())),
            Request::FinishRecognition { window, .. } => Some(("finish", window.0, 0)),
            _ => None,
        })
        .collect()
}

#[test]
fn capture_opens_only_after_both_recognizers_are_ready() {
    let mut meeting = Meeting::new(live());
    let started = meeting.start(start_request());
    assert_eq!(states(&started), [MeetingState::Preparing]);
    assert_eq!(
        requests(&started),
        [
            Request::PrepareRecognizer { source: System },
            Request::PrepareRecognizer { source: Microphone },
        ]
    );
    assert!(requests(&meeting.prepare(System)).is_empty());
    assert_eq!(
        requests(&meeting.prepare(Microphone)),
        [
            Request::OpenArchive,
            Request::OpenRecognition {
                source: System,
                window: WindowIndex(0),
            },
            Request::OpenRecognition {
                source: Microphone,
                window: WindowIndex(0),
            },
            Request::StartSystemCapture,
        ]
    );
    assert_eq!(
        requests(&meeting.open_capture(System)),
        [Request::StartMicrophoneCapture {
            device: DeviceSelection::SystemDefault,
        }]
    );
    let recording = meeting.open_capture(Microphone);
    assert!(requests(&recording).is_empty());
    assert_eq!(states(&recording), [MeetingState::Recording]);
    assert_eq!(returned(&recording), Some((Call::Start, Ok(()))));
}

#[test]
fn a_second_start_is_refused_without_disturbing_the_first() {
    let mut meeting = Meeting::recording(live());
    let refused = meeting.try_send(Input::Start(start_request())).unwrap_err();
    assert_eq!(refused.code, code::ALREADY_ACTIVE);
    assert!(!requests(&meeting.capture(System, 10.0, SECOND, 0.5)).is_empty());
}

#[test]
fn a_microphone_that_cannot_open_leaves_the_system_recording() {
    let mut meeting = Meeting::new(live());
    meeting.start(start_request());
    meeting.prepare(System);
    meeting.prepare(Microphone);
    meeting.open_capture(System);
    let opened = meeting.complete(Completion::CaptureStarted {
        source: Microphone,
        result: Err(provider_failure("meeting-microphone-start-failed")),
    });
    assert_eq!(
        failure_codes(&opened),
        [(Microphone, "meeting-microphone-start-failed".to_owned())]
    );
    assert_eq!(states(&opened), [MeetingState::Recording]);
    assert_eq!(returned(&opened), Some((Call::Start, Ok(()))));
    let phantom = meeting.finish_window(Microphone, 0, "audio that never arrived");
    assert!(released(&phantom).is_empty());
    let captured = meeting.capture(System, 10.0, SECOND, 0.5);
    assert_eq!(windows_touched(&captured), [("feed", 0, SECOND)]);
}

#[test]
fn a_system_that_cannot_open_fails_the_start_after_releasing_everything() {
    let mut meeting = Meeting::new(live());
    meeting.start(start_request());
    meeting.prepare(System);
    meeting.prepare(Microphone);
    let failed = meeting.complete(Completion::CaptureStarted {
        source: System,
        result: Err(provider_failure("system-denied")),
    });
    assert_eq!(
        requests(&failed),
        [
            Request::CancelTake,
            Request::StopCapture { source: System },
            Request::CloseArchive,
        ]
    );
    assert_eq!(returned(&failed), None);
    assert!(settled(&meeting.complete(Completion::CaptureStopped { source: System })).is_none());
    let released = meeting.close_archive(0, 0);
    assert_eq!(
        returned(&released),
        Some((Call::Start, Err("system-denied".to_owned())))
    );
    assert_eq!(settled(&released).unwrap().state, MeetingState::Failed);
}

#[test]
fn one_failing_recognizer_never_silences_the_other_lane() {
    let mut meeting = Meeting::recording(live());
    meeting.capture(System, 10.0, SECOND, 0.5);
    meeting.capture(Microphone, 10.0, SECOND, 0.5);
    let failed = meeting.end_recognition(Microphone, 0, Some(provider_failure("http-401")));
    assert_eq!(
        failure_codes(&failed),
        [(Microphone, "http-401".to_owned())]
    );

    let microphone = requests(&meeting.capture(Microphone, 11.0, SECOND, 0.5));
    assert!(matches!(
        microphone.as_slice(),
        [Request::AppendArchive {
            source: Microphone,
            start_sample: 16_000,
            ..
        }]
    ));
    let system = meeting.capture(System, 11.0, SECOND / 4, 0.5);
    assert_eq!(windows_touched(&system), [("feed", 0, SECOND / 4)]);

    meeting.send(Input::Stop);
    meeting.close_captures();
    meeting.finish_window(System, 0, "still here");
    let result = settled(&meeting.close_archive(20_000, 32_000)).unwrap();
    assert_eq!(result.state, MeetingState::Partial);
    assert_eq!(result.raw_segments[0].text(), "still here");
    assert_eq!(
        result.source_failures.keys().collect::<Vec<_>>(),
        [&Microphone]
    );
    assert_eq!(result.lane_outcomes[&System], LaneOutcome::Captured);
    assert_eq!(result.lane_outcomes[&Microphone], LaneOutcome::Truncated);
}

#[test]
fn the_meeting_stops_only_when_the_last_lane_is_lost() {
    let mut meeting = Meeting::recording(live());
    let first = meeting.complete(Completion::CaptureEnded {
        source: System,
        failure: None,
    });
    assert_eq!(
        failure_codes(&first),
        [(System, code::SYSTEM_ENDED.to_owned())]
    );
    assert!(states(&first).is_empty());
    let second = meeting.complete(Completion::CaptureEnded {
        source: Microphone,
        failure: Some(provider_failure("device-lost")),
    });
    assert_eq!(
        failure_codes(&second),
        [(Microphone, "device-lost".to_owned())]
    );
    assert_eq!(states(&second), [MeetingState::Stopping]);
}

#[test]
fn a_packet_across_an_edge_is_cut_at_the_exact_sample() {
    let mut meeting = Meeting::recording(live());
    let crossed = meeting.capture(System, 39.5, SECOND, 0.5);
    assert_eq!(
        windows_touched(&crossed),
        [
            ("feed", 0, 8_000),
            ("finish", 0, 0),
            ("open", 1, 0),
            ("feed", 1, 8_000),
        ]
    );
    assert_eq!(
        released(&meeting.finish_window(System, 0, "before")),
        [(System, 29.5, 30.0, "before".to_owned())]
    );
    assert_eq!(
        released(&meeting.finish_window(System, 1, "after")),
        [(System, 30.0, 30.5, "after".to_owned())]
    );
}

#[test]
fn a_capture_gap_skips_whole_windows_but_keeps_the_grid() {
    let mut meeting = Meeting::recording(live());
    meeting.capture(System, 10.0, SECOND, 0.5);
    let resumed = meeting.capture(System, 105.0, SECOND, 0.5);
    assert_eq!(
        windows_touched(&resumed),
        [("finish", 0, 0), ("open", 3, 0), ("feed", 3, SECOND)]
    );
}

#[test]
fn text_is_released_in_window_order_whatever_settles_first() {
    let mut meeting = Meeting::recording(live());
    meeting.capture(System, 10.0, SECOND, 0.5);
    meeting.capture(System, 40.0, SECOND, 0.5);
    assert!(released(&meeting.finish_window(System, 1, "second")).is_empty());
    assert_eq!(
        released(&meeting.finish_window(System, 0, "first")),
        [
            (System, 0.0, 1.0, "first".to_owned()),
            (System, 30.0, 31.0, "second".to_owned()),
        ]
    );
}

#[test]
fn a_recognizer_two_windows_behind_fails_its_lane_and_keeps_both_windows() {
    let mut meeting = Meeting::recording(live());
    meeting.capture(System, 10.0, SECOND, 0.5);
    meeting.capture(System, 40.0, SECOND, 0.5);
    let overrun = meeting.capture(System, 70.0, SECOND, 0.5);
    assert_eq!(
        failure_codes(&overrun),
        [(System, code::WINDOW_BACKLOG.to_owned())]
    );
    assert_eq!(windows_touched(&overrun), [("finish", 1, 0)]);
    assert_eq!(
        released(&meeting.finish_window(System, 0, "first")).len(),
        1
    );
    assert_eq!(
        released(&meeting.finish_window(System, 1, "second")).len(),
        1
    );
}

#[test]
fn audio_a_recognizer_never_drains_fails_the_lane_by_naming_the_limit() {
    let mut meeting = Meeting::recording(live());
    meeting.capture(System, 10.0, SECOND, 0.5);
    meeting.capture(System, 11.0, SECOND, 0.5);
    let overflow = meeting.capture(System, 12.0, SECOND, 0.5);
    let failure = events(&overflow)
        .into_iter()
        .find_map(|event| match event {
            Event::SourceFailed(System, failure) => Some(failure),
            _ => None,
        })
        .unwrap();
    assert_eq!(failure.code, code::AUDIO_OVERFLOW);
    assert_eq!(
        failure.message,
        "max_buffered_samples=32768, buffered_samples=32000, asked_samples=16000"
    );
    assert!(
        requests(&overflow)
            .iter()
            .any(|request| matches!(request, Request::AppendArchive { .. }))
    );
}

#[test]
fn a_failed_archive_write_stops_recognition_of_that_lane_only() {
    let mut meeting = Meeting::recording(live());
    meeting.capture(System, 10.0, SECOND, 0.5);
    let failed = meeting.complete(Completion::ArchiveAppended {
        source: System,
        result: Err(provider_failure("disk-full")),
    });
    assert_eq!(failure_codes(&failed), [(System, "disk-full".to_owned())]);
    assert_eq!(windows_touched(&failed), [("finish", 0, 0)]);
    assert!(windows_touched(&meeting.capture(System, 11.0, SECOND, 0.5)).is_empty());
    assert_eq!(
        windows_touched(&meeting.capture(Microphone, 11.0, SECOND, 0.5)),
        [("feed", 0, SECOND)]
    );
}

#[test]
fn lane_state_is_reported_on_change_rather_than_per_packet() {
    let mut meeting = Meeting::recording(live());
    let mut effects = Vec::new();
    for (tenth, value) in [(0, 0.0), (1, 0.0), (2, 0.5), (3, 0.5), (4, 0.0)] {
        let host_seconds = 10.0 + f64::from(tenth) / 10.0;
        effects.extend(meeting.capture(System, host_seconds, 1_600, value));
    }
    let reported: Vec<_> = events(&effects)
        .into_iter()
        .filter_map(|event| match event {
            Event::SourceState(System, state) => Some(state),
            _ => None,
        })
        .collect();
    assert_eq!(
        reported,
        [SourceState::Active, SourceState::WaitingForSignal]
    );
}
