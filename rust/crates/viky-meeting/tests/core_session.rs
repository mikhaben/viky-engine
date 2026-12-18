#![forbid(unsafe_code)]

use viky_core::{EngineFailure, ModuleKind};
use viky_meeting::{
    Call, Completion, DeviceSelection, Effect, Epoch, Failure, Input, LaneConfig, MeetingConfig,
    MeetingSession, Source, StartRequest,
};

#[test]
fn an_engine_failure_returns_from_a_meeting_start_with_its_details() {
    let mut meeting = MeetingSession::new(MeetingConfig {
        system: LaneConfig {
            streaming: true,
            window_seconds: 30.0,
        },
        microphone: None,
        labels_speakers: false,
        finalization_deadline_seconds: None,
    })
    .expect("the configuration is valid");
    meeting
        .step(
            0.0,
            Input::Start(StartRequest {
                id_seed: [7; 16],
                archives_audio: false,
                microphone_device: DeviceSelection::SystemDefault,
                known_speakers: Vec::new(),
            }),
        )
        .expect("the meeting starts");

    let busy = EngineFailure {
        underlying: Some("upstream".to_owned()),
        retry_after_seconds: Some(2.5),
        retryable: Some(true),
        ..EngineFailure::recoverable(ModuleKind::Stt, "http-429", "slow down")
    };
    let effects = meeting
        .step(
            1.0,
            Input::Completion {
                epoch: Epoch(1),
                completion: Completion::RecognizerPrepared {
                    source: Source::System,
                    result: Err(busy.clone().into()),
                },
            },
        )
        .expect("the completion is accepted");
    let returned = effects
        .into_iter()
        .find_map(|effect| match effect {
            Effect::Returned {
                call: Call::Start,
                result: Err(failure),
            } => Some(failure),
            _ => None,
        })
        .expect("the start returned the failure");
    assert_eq!(EngineFailure::from(returned), busy);
}

#[test]
fn every_failure_module_and_kind_survives_both_directions() {
    for (module, name) in [
        (ModuleKind::AudioInput, "AudioInput"),
        (ModuleKind::AudioOutput, "AudioOutput"),
        (ModuleKind::Stt, "Stt"),
        (ModuleKind::Tts, "Tts"),
        (ModuleKind::Aec, "Aec"),
        (ModuleKind::Session, "Session"),
    ] {
        for (failure, kind) in [
            (EngineFailure::fatal(module, "code", "message"), "Fatal"),
            (
                EngineFailure::recoverable(module, "code", "message"),
                "Recoverable",
            ),
        ] {
            let domain = Failure::from(failure.clone());
            assert_eq!(format!("{:?}", domain.module), name);
            assert_eq!(format!("{:?}", domain.kind), kind);
            assert_eq!(EngineFailure::from(domain), failure);
        }
    }
}
