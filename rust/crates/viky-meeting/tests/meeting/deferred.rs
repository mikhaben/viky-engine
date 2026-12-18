use std::collections::BTreeMap;

use viky_meeting::{
    ArchiveSummary, Call, Completion, Effect, Event, Failure, FailureModule, Input, LaneConfig,
    MeetingConfig, MeetingState, Request, StartRequest, code,
};

use crate::support::{
    Meeting, Microphone, SECOND, System, deferred, live, requests, returned, settled,
    start_request, states, summary,
};

#[test]
fn recording_first_decodes_only_after_the_archive_is_closed() {
    let mut meeting = Meeting::recording(deferred());
    let mut recorded = meeting.capture(System, 10.0, SECOND, 0.5);
    recorded.extend(meeting.capture(Microphone, 10.0, SECOND, 0.5));
    assert!(
        requests(&recorded)
            .iter()
            .all(|request| matches!(request, Request::AppendArchive { .. }))
    );
    meeting.send(Input::Stop);
    let drained = meeting.close_captures();
    assert_eq!(states(&drained), [MeetingState::Transcribing]);
    assert_eq!(requests(&drained), [Request::CloseArchive]);

    let closed = meeting.close_archive(16_000, 16_000);
    assert_eq!(
        requests(&closed)[0],
        Request::InspectArchive { source: System }
    );
    let mut finished = Vec::new();
    for (source, text) in [(System, "theirs"), (Microphone, "mine")] {
        let inspected = meeting.inspect(source, 16_000);
        assert!(requests(&inspected).contains(&Request::PrepareRecognizer { source }));
        let prepared = meeting.prepare(source);
        assert!(requests(&prepared).contains(&Request::ReadArchive {
            source,
            start_sample: 0,
            sample_count: 16_000,
        }));
        meeting.read(source, 0, SECOND);
        finished = meeting.finish_window(source, 0, text);
    }
    let result = settled(&finished).unwrap();
    assert_eq!(result.state, MeetingState::Completed);
    assert_eq!(
        result.raw_segments.iter().map(summary).collect::<Vec<_>>(),
        [
            (Microphone, 0.0, 1.0, "mine".to_owned()),
            (System, 0.0, 1.0, "theirs".to_owned()),
        ]
    );
}

#[test]
fn cancelling_during_deferred_archive_close_waits_for_verification() {
    let mut meeting = Meeting::recording(deferred());
    for source in [System, Microphone] {
        meeting.capture(source, 10.0, SECOND, 0.5);
        meeting.complete(Completion::ArchiveAppended {
            source,
            result: Ok(()),
        });
    }
    meeting.send(Input::Stop);
    let closing = meeting.close_captures();
    assert_eq!(states(&closing), [MeetingState::Transcribing]);
    assert_eq!(requests(&closing), [Request::CloseArchive]);

    let cancelling = meeting.send(Input::Cancel);
    assert!(!cancelling.iter().any(|effect| {
        matches!(
            effect,
            Effect::Emit(Event::Finished(_)) | Effect::Settled(_)
        )
    }));
    assert_eq!(requests(&cancelling), [Request::CancelTake]);
    assert!(meeting.send(Input::Cancel).is_empty());

    let failure = Failure::new(
        FailureModule::AudioInput,
        "meeting-audio-validation-failed",
        "system archive could not be verified",
    );
    let verified = Completion::ArchiveClosed(ArchiveSummary {
        frame_counts: BTreeMap::from([(System, 0), (Microphone, SECOND as u64)]),
        failures: BTreeMap::from([(System, failure.clone())]),
    });
    let finished = meeting.complete(verified.clone());
    assert!(requests(&finished).is_empty());
    let result = settled(&finished).unwrap();
    assert_eq!(result.state, MeetingState::Cancelled);
    assert_eq!(
        result.archive_contains_frames,
        BTreeMap::from([(System, false), (Microphone, true)])
    );
    assert_eq!(result.source_failures, BTreeMap::from([(System, failure)]));
    assert!(result.raw_segments.is_empty());
    let terminal_effects: Vec<_> = finished
        .into_iter()
        .filter(|effect| {
            matches!(
                effect,
                Effect::Emit(Event::Finished(_)) | Effect::Settled(_)
            )
        })
        .collect();
    assert_eq!(
        terminal_effects,
        [
            Effect::Emit(Event::Finished(Box::new(result.clone()))),
            Effect::Settled(Box::new(result)),
        ]
    );
    assert!(meeting.complete(verified).is_empty());
}

#[test]
fn a_start_that_could_never_produce_text_is_refused() {
    let mixed = MeetingConfig {
        microphone: Some(LaneConfig {
            streaming: false,
            window_seconds: 30.0,
        }),
        ..live()
    };
    let unarchived = StartRequest {
        archives_audio: false,
        ..start_request()
    };
    for (config, request, expected) in [
        (mixed, start_request(), code::MIXED_MODES),
        (deferred(), unarchived, code::DEFERRED_NEEDS_ARCHIVE),
    ] {
        let mut meeting = Meeting::new(config);
        let refused = meeting.start(request);
        assert_eq!(requests(&refused), [Request::CancelTake]);
        assert_eq!(
            returned(&refused),
            Some((Call::Start, Err(expected.to_owned())))
        );
        assert_eq!(settled(&refused).unwrap().state, MeetingState::Failed);
    }
}

#[test]
fn losing_archive_space_ends_a_deferred_meeting_and_still_decodes_it() {
    let mut meeting = Meeting::recording(deferred());
    meeting.capture(System, 10.0, SECOND, 0.5);
    meeting.capture(Microphone, 10.0, SECOND, 0.5);
    assert_eq!(
        states(&meeting.send(Input::StopArchiving)),
        [MeetingState::Stopping]
    );
    meeting.close_captures();
    meeting.close_archive(16_000, 16_000);
    let mut finished = Vec::new();
    for source in [System, Microphone] {
        meeting.inspect(source, 16_000);
        meeting.prepare(source);
        meeting.read(source, 0, SECOND);
        finished = meeting.finish_window(source, 0, "words");
    }
    let result = settled(&finished).unwrap();
    assert_eq!(result.state, MeetingState::Partial);
    assert_eq!(result.raw_segments.len(), 2);
    assert_eq!(
        result.source_failures[&System].code,
        code::DEFERRED_ARCHIVE_STOPPED
    );
    assert!(!result.source_failures.contains_key(&Microphone));
}
