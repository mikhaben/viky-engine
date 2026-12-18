use std::collections::BTreeMap;

use viky_meeting::{
    Completion, DiarizerShape, Effect, Event, Failure, Grid, Input, LabelMode, LabelOutput,
    LabelRequest, LabelResult, LabelledWindow, LaneLabeller, MeetingConfig, MeetingState,
    OperationId, Request, SpeakerId, SpeakerProfile, code,
};

use crate::support::{
    Meeting, Microphone, SECOND, System, events, label_operation, live, provider_failure, requests,
    settled, summary, timer,
};

const SHAPE: DiarizerShape = DiarizerShape {
    slot_count: 1,
    frame_seconds: 0.5,
    embeds_voices: false,
};
const FRAMES_PER_WINDOW: usize = 60;

fn labeller(known_speakers: Vec<SpeakerProfile>) -> LaneLabeller {
    LaneLabeller::new(
        System,
        LabelMode::Live(Grid::DELIVERY),
        known_speakers,
        [3; 16],
    )
}

fn operation(outputs: &[LabelOutput]) -> LabelRequest {
    outputs
        .iter()
        .find_map(|output| match output {
            LabelOutput::Request(request) => Some(request.clone()),
            _ => None,
        })
        .expect("the labeller asks for its next operation")
}

fn id(request: &LabelRequest) -> OperationId {
    match request {
        LabelRequest::Diarize { operation, .. }
        | LabelRequest::FinishDiarizer { operation }
        | LabelRequest::Embed { operation, .. }
        | LabelRequest::DecodeTurn { operation, .. } => *operation,
    }
}

fn windows(outputs: &[LabelOutput]) -> Vec<LabelledWindow> {
    outputs
        .iter()
        .filter_map(|output| match output {
            LabelOutput::Window(window) => Some(window.clone()),
            _ => None,
        })
        .collect()
}

fn failure(outputs: &[LabelOutput]) -> Option<&Failure> {
    outputs.iter().find_map(|output| match output {
        LabelOutput::Failed(failure) => Some(failure),
        _ => None,
    })
}

fn one_spoken_window(labeller: &mut LaneLabeller, window: u64) -> Vec<LabelOutput> {
    let diarize = operation(&labeller.append(window * 480_000, vec![0.5; 480_000].into()));
    labeller.complete(
        id(&diarize),
        Ok(LabelResult::Probabilities(vec![0.9; FRAMES_PER_WINDOW])),
    )
}

#[test]
fn a_spoken_window_is_cut_decoded_and_delivered_whole() {
    let mut labeller = labeller(Vec::new());
    labeller.opened(SHAPE);
    let turn = operation(&one_spoken_window(&mut labeller, 0));
    let LabelRequest::DecodeTurn { samples, .. } = &turn else {
        panic!("a settled window asks for its turn, got {turn:?}");
    };
    assert_eq!(samples.len(), 480_000);
    let delivered = windows(&labeller.complete(id(&turn), Ok(LabelResult::Text("hello".into()))));
    assert_eq!(delivered.len(), 1);
    assert_eq!(delivered[0].index.0, 0);
    assert_eq!(
        delivered[0]
            .segments
            .iter()
            .map(summary)
            .collect::<Vec<_>>(),
        [(System, 0.0, 30.0, "hello".to_owned())]
    );

    let flush = operation(&labeller.end_input());
    assert!(matches!(flush, LabelRequest::FinishDiarizer { .. }));
    let finished = labeller.complete(id(&flush), Ok(LabelResult::Probabilities(Vec::new())));
    assert_eq!(finished, [LabelOutput::Finished { end_seconds: 30.0 }]);
    assert_eq!(labeller.retained_samples(), 0);
}

#[test]
fn a_known_voice_is_renamed_before_its_window_is_delivered() {
    let maria = SpeakerProfile {
        id: SpeakerId::new("maria"),
        name: Some("Maria".to_owned()),
        embedding: vec![1.0, 0.0],
    };
    let mut labeller = labeller(vec![maria.clone()]);
    labeller.opened(DiarizerShape {
        embeds_voices: true,
        ..SHAPE
    });
    let embed = operation(&one_spoken_window(&mut labeller, 0));
    let LabelRequest::Embed { samples, .. } = &embed else {
        panic!("ten seconds of solo speech ask for an embedding, got {embed:?}");
    };
    assert_eq!(samples.len(), 160_000);

    let matched = labeller.complete(id(&embed), Ok(LabelResult::Embedding(vec![2.0, 0.0])));
    assert!(matches!(
        &matched[0],
        LabelOutput::Remap { to, name, .. }
            if *to == maria.id && name.as_deref() == Some("Maria")
    ));
    let turn = operation(&matched);
    let delivered = windows(&labeller.complete(id(&turn), Ok(LabelResult::Text("ciao".into()))));
    assert_eq!(delivered[0].segments[0].speaker(), Some(&maria.id));
    assert_eq!(labeller.speakers(), [maria]);
}

#[test]
fn a_broken_embedder_costs_names_but_not_labels() {
    let mut labeller = labeller(Vec::new());
    labeller.opened(DiarizerShape {
        embeds_voices: true,
        ..SHAPE
    });
    let embed = operation(&one_spoken_window(&mut labeller, 0));
    let turn = operation(&labeller.complete(id(&embed), Err(provider_failure("embedder-failed"))));
    let delivered = windows(&labeller.complete(id(&turn), Ok(LabelResult::Text("hi".into()))));
    assert!(delivered[0].segments[0].speaker().is_some());
    assert!(labeller.speakers().is_empty());
}

#[test]
fn a_decoder_two_windows_behind_stops_labelling_by_name() {
    let mut labeller = labeller(Vec::new());
    labeller.opened(SHAPE);
    assert_eq!(failure(&one_spoken_window(&mut labeller, 0)), None);
    assert_eq!(failure(&one_spoken_window(&mut labeller, 1)), None);
    let third = one_spoken_window(&mut labeller, 2);
    assert_eq!(failure(&third).unwrap().code, code::LABELLER_BACKLOG);
}

#[test]
fn audio_waiting_for_a_slow_model_is_bounded() {
    let mut labeller = labeller(Vec::new());
    assert!(labeller.append(0, vec![0.5; 480_000].into()).is_empty());
    let overflow = labeller.append(480_000, vec![0.5; 1].into());
    let failure = failure(&overflow).unwrap();
    assert_eq!(failure.code, code::AUDIO_OVERFLOW);
    assert_eq!(
        failure.message,
        "max_buffered_samples=480000, buffered_samples=480000, asked_samples=1"
    );
}

#[test]
fn a_capture_gap_reaches_the_diarizer_as_silence() {
    let mut labeller = labeller(Vec::new());
    labeller.opened(SHAPE);
    let gap = operation(&labeller.append(16_000, vec![0.5; 8_000].into()));
    let LabelRequest::Diarize { samples, .. } = &gap else {
        panic!("a gap is diarized, got {gap:?}");
    };
    assert_eq!((samples.len(), samples[0]), (16_000, 0.0));
    let spoken =
        operation(&labeller.complete(id(&gap), Ok(LabelResult::Probabilities(vec![0.0, 0.0]))));
    let LabelRequest::Diarize { samples, .. } = &spoken else {
        panic!("speech follows the gap, got {spoken:?}");
    };
    assert_eq!((samples.len(), samples[0]), (8_000, 0.5));
}

fn labelled() -> Meeting {
    let mut meeting = Meeting::recording(MeetingConfig {
        labels_speakers: true,
        ..live()
    });
    meeting.complete(Completion::DiarizerOpened {
        source: Microphone,
        result: Ok(SHAPE),
    });
    meeting
}

fn answer(meeting: &mut Meeting, effects: &[Effect], result: LabelResult) -> Vec<Effect> {
    let operation = label_operation(effects);
    meeting.complete(Completion::Labelled {
        source: Microphone,
        operation,
        result: Ok(result),
    })
}

#[test]
fn losing_labels_on_one_lane_keeps_its_text_and_the_other_lanes_labels() {
    let mut meeting = labelled();
    let stopped = meeting.complete(Completion::DiarizerOpened {
        source: System,
        result: Err(provider_failure("diarizer-missing")),
    });
    assert!(requests(&stopped).contains(&Request::CancelLabelling { source: System }));
    assert!(matches!(
        events(&stopped).as_slice(),
        [Event::LabellingStopped(System, _)]
    ));

    meeting.capture(System, 10.0, SECOND, 0.5);
    let captured = meeting.capture(Microphone, 10.0, SECOND, 0.5);
    answer(
        &mut meeting,
        &captured,
        LabelResult::Probabilities(vec![0.9, 0.9]),
    );
    meeting.send(Input::Stop);
    let drained = meeting.close_captures();
    meeting.finish_window(System, 0, "theirs");
    meeting.finish_window(Microphone, 0, "raw mine");
    let flushed = answer(
        &mut meeting,
        &drained,
        LabelResult::Probabilities(Vec::new()),
    );
    let labelled = answer(&mut meeting, &flushed, LabelResult::Text("mine".into()));
    assert_eq!(requests(&labelled).last(), Some(&Request::CloseArchive));

    let result = settled(&meeting.close_archive(16_000, 16_000)).unwrap();
    assert_eq!(result.state, MeetingState::Completed);
    assert_eq!(
        result.labelling_complete,
        BTreeMap::from([(System, false), (Microphone, true)])
    );
    let merged = result.merged_segments();
    assert_eq!(
        merged.iter().map(summary).collect::<Vec<_>>(),
        [
            (Microphone, 0.0, 1.0, "mine".to_owned()),
            (System, 0.0, 1.0, "theirs".to_owned()),
        ]
    );
    assert_eq!(merged[0].speaker(), Some(&SpeakerId::lane_owner()));
}

#[test]
fn labels_that_never_finish_are_cut_without_failing_the_meeting() {
    let mut meeting = labelled();
    meeting.capture(System, 10.0, SECOND, 0.5);
    meeting.capture(Microphone, 10.0, SECOND, 0.5);
    meeting.send(Input::Stop);
    meeting.close_captures();
    meeting.finish_window(System, 0, "theirs");
    let deadline = timer(&meeting.finish_window(Microphone, 0, "mine"));
    let cut = meeting.complete(Completion::TimerFired(deadline));
    let stopped: Vec<_> = events(&cut)
        .into_iter()
        .filter_map(|event| match event {
            Event::LabellingStopped(source, failure) => Some((source, failure.code.into_owned())),
            _ => None,
        })
        .collect();
    assert_eq!(
        stopped,
        [
            (System, code::LABELLING_DEADLINE.to_owned()),
            (Microphone, code::LABELLING_DEADLINE.to_owned()),
        ]
    );
    let result = settled(&meeting.close_archive(16_000, 16_000)).unwrap();
    assert_eq!(result.state, MeetingState::Completed);
    assert_eq!(result.raw_segments.len(), 2);
}
