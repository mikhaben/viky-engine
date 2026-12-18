#![forbid(unsafe_code)]

use viky_core::{Capabilities, EngineEvent, EngineFailure, ModuleKind, Session, SessionPolicy};
use viky_tts::{
    AdapterId, Effect, EndReason, Failure, Input, InputKind, RequestId, RunEvent, RunId, SpeakMode,
    SpeechEvent, SpeechPolicy, SpeechQueue, SpeechRequest,
};

struct Host {
    session: Session,
    speech: SpeechQueue,
    at: viky_core::HostTime,
}

impl Host {
    fn speech(&mut self, kind: InputKind) -> Vec<Effect> {
        self.speech.step(Input {
            at: self.at.into(),
            kind,
        })
    }

    fn session(&mut self, kind: viky_core::InputKind) -> Vec<viky_core::Effect> {
        self.session
            .step(viky_core::Input { at: self.at, kind })
            .expect("the session is open")
    }
}

#[test]
fn a_fatal_output_failure_ends_the_session_with_its_details_and_shared_clock() {
    let capabilities = Capabilities {
        audio_output: true,
        tts: true,
        ..Capabilities::default()
    };
    let mut host = Host {
        session: Session::new(capabilities, SessionPolicy::default())
            .expect("the default policy is valid"),
        speech: SpeechQueue::new(SpeechPolicy::new(1, 0.0).expect("the policy is valid")),
        at: viky_core::HostTime {
            nanoseconds: 1_000_000_000,
        },
    };
    assert_eq!(
        host.session(viky_core::InputKind::Speak),
        [viky_core::Effect::UseSpeech]
    );
    host.speech(InputKind::Speak {
        request: SpeechRequest {
            id: RequestId("a".to_owned()),
            adapter: AdapterId(1),
            text: "hello".to_owned(),
            voice: None,
        },
        mode: SpeakMode::Enqueue,
    });

    host.at.nanoseconds += 40_000_000;
    let lost = EngineFailure {
        underlying: Some("device 7".to_owned()),
        retry_after_seconds: Some(1.5),
        retryable: Some(false),
        ..EngineFailure::fatal(
            ModuleKind::AudioOutput,
            "output-lost",
            "the speaker went away",
        )
    };
    let ended = host.speech(InputKind::Run {
        run: RunId(1),
        event: RunEvent::SynthesisFailed(lost.clone().into()),
    });
    assert!(ended.iter().any(|effect| matches!(
        effect,
        Effect::Emit(SpeechEvent::Ended { reason: EndReason::Failed(_), timing, .. })
            if timing.tts_ms == Some(40.0)
    )));
    let failure = ended
        .into_iter()
        .find_map(|effect| match effect {
            Effect::Emit(SpeechEvent::EngineError { failure }) => Some(failure),
            _ => None,
        })
        .expect("a fatal failure ends speech");

    let effects = host.session(viky_core::InputKind::SpeechFailed {
        failure: failure.into(),
    });
    assert_eq!(
        effects.first(),
        Some(&viky_core::Effect::Emit(EngineEvent::EngineError {
            failure: lost
        }))
    );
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
