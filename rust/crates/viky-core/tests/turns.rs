use viky_core::{
    CancelReason, Capabilities, ChunkStats, Effect, EngineEvent, EngineFailure, HostTime, Input,
    InputKind, ModuleKind, OperationId, PolicyVerdict, Session, SessionPolicy, SessionState,
    SttMode, Transcript, TranscriptState, TurnId, TurnOrigin,
};

const CAPTURE_ONLY: Capabilities = Capabilities {
    audio_input: true,
    audio_output: false,
    stt: None,
    tts: false,
};
const BATCH: Capabilities = Capabilities {
    stt: Some(SttMode::Batch),
    ..CAPTURE_ONLY
};
const STREAMING: Capabilities = Capabilities {
    stt: Some(SttMode::Streaming),
    ..CAPTURE_ONLY
};
const MIXED: Capabilities = Capabilities {
    audio_output: true,
    tts: true,
    ..STREAMING
};

struct Driver {
    session: Session,
    milliseconds: u64,
    effects: Vec<Effect>,
}

impl Driver {
    fn new(capabilities: Capabilities, policy: SessionPolicy) -> Self {
        Self {
            session: Session::new(capabilities, policy).expect("the test policy is valid"),
            milliseconds: 0,
            effects: Vec::new(),
        }
    }

    fn send(&mut self, kind: InputKind) -> Vec<Effect> {
        let effects = self.try_send(kind).expect("the session is open");
        self.effects.extend(effects.clone());
        effects
    }

    fn try_send(&mut self, kind: InputKind) -> Result<Vec<Effect>, EngineFailure> {
        self.session.step(Input {
            at: HostTime {
                nanoseconds: self.milliseconds * 1_000_000,
            },
            kind,
        })
    }

    fn start(&mut self, transcribe: bool) -> Vec<Effect> {
        self.send(InputKind::StartTurn {
            origin: TurnOrigin::Human,
            transcribe,
        })
    }

    fn speak_for(&mut self, samples: u64, peak: f32) -> Vec<Effect> {
        let capture = self.capture();
        self.send(InputKind::Audio {
            capture,
            stats: ChunkStats {
                sample_count: samples,
                rms: peak,
                peak,
            },
        })
    }

    fn capture(&self) -> OperationId {
        self.latest(|effect| match effect {
            Effect::StartCapture { capture } => Some(*capture),
            _ => None,
        })
    }

    fn stt(&self) -> OperationId {
        self.latest(|effect| match effect {
            Effect::BeginBatchStt { stt } | Effect::BeginStreamingStt { stt } => Some(*stt),
            _ => None,
        })
    }

    fn timer(&self, expected_seconds: f64) -> OperationId {
        self.latest(|effect| match effect {
            Effect::StartTimer { timer, seconds } if *seconds == expected_seconds => Some(*timer),
            _ => None,
        })
    }

    fn latest(&self, find: impl Fn(&Effect) -> Option<OperationId>) -> OperationId {
        self.effects
            .iter()
            .rev()
            .find_map(find)
            .expect("the session issued the operation")
    }

    fn trace(&self) -> Vec<String> {
        trace(&self.effects)
    }
}

fn trace(effects: &[Effect]) -> Vec<String> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::Emit(EngineEvent::SessionState(state)) => Some(format!("{state:?}")),
            Effect::Emit(EngineEvent::TurnStarted { turn, .. }) => {
                Some(format!("started({})", turn.0))
            }
            Effect::Emit(EngineEvent::SttPartial { turn, text, .. }) => {
                Some(format!("partial({},{text})", turn.0))
            }
            Effect::Emit(EngineEvent::TurnCompleted {
                turn, transcript, ..
            }) => Some(format!("completed({},{})", turn.0, transcript.text)),
            Effect::Emit(EngineEvent::TurnFailed { turn, failure, .. }) => {
                Some(format!("failed({},{})", turn.0, failure.code))
            }
            Effect::Emit(EngineEvent::TurnCancelled { turn, reason, .. }) => {
                Some(format!("cancelled({},{reason:?})", turn.0))
            }
            Effect::Emit(EngineEvent::EngineError { failure }) => {
                Some(format!("error({})", failure.code))
            }
            _ => None,
        })
        .collect()
}

fn final_text(text: &str) -> Transcript {
    Transcript::new(text, TranscriptState::Final)
}

fn unauthorized() -> EngineFailure {
    EngineFailure::recoverable(ModuleKind::Stt, "http-401", "synthetic rejection")
}

fn dead_model() -> EngineFailure {
    EngineFailure::fatal(ModuleKind::Stt, "model-dead", "synthetic fatal failure")
}

enum EarlyEnd {
    Failure(EngineFailure),
    NoFinal,
    ProviderCancellation,
    Final,
}

fn end_stt(driver: &mut Driver, end: EarlyEnd) -> Vec<Effect> {
    let stt = driver.stt();
    match end {
        EarlyEnd::Failure(failure) => driver.send(InputKind::SttFailed { stt, failure }),
        EarlyEnd::NoFinal => driver.send(InputKind::SttEnded { stt }),
        EarlyEnd::ProviderCancellation => driver.send(InputKind::SttCancelled { stt }),
        EarlyEnd::Final => {
            driver.send(InputKind::SttResult {
                stt,
                transcript: final_text("early"),
            });
            driver.send(InputKind::SttEnded { stt })
        }
    }
}

#[test]
fn a_capture_only_turn_completes_empty_without_stt() {
    let mut driver = Driver::new(
        CAPTURE_ONLY,
        SessionPolicy {
            retain_take_audio: true,
            ..SessionPolicy::default()
        },
    );
    driver.start(false);
    driver.speak_for(16_000, 0.5);
    driver.milliseconds = 1_000;
    let stopped = driver.send(InputKind::StopTurn);

    assert_eq!(
        driver.trace(),
        ["started(1)", "Capturing", "completed(1,)", "Idle"]
    );
    let retained = stopped
        .iter()
        .position(|effect| *effect == Effect::RetainTake { turn: TurnId(1) })
        .expect("the take is retained");
    let completed = stopped
        .iter()
        .position(|effect| matches!(effect, Effect::Emit(EngineEvent::TurnCompleted { .. })))
        .expect("the turn completes");
    assert!(retained < completed);
    assert!(driver.effects.iter().all(|effect| !matches!(
        effect,
        Effect::BeginBatchStt { .. }
            | Effect::BeginStreamingStt { .. }
            | Effect::FinalizeStt { .. }
            | Effect::CancelStt { .. }
    )));
}

#[test]
fn the_take_gate_includes_both_boundaries() {
    let policy = SessionPolicy::default();
    let floor = 10.0_f64.powf(-45.0 / 20.0) as f32;
    for (samples, peak, accepted) in [
        (4_800, floor, true),
        (4_799, floor, false),
        (4_800, floor.next_down(), false),
    ] {
        let mut driver = Driver::new(CAPTURE_ONLY, policy);
        driver.start(false);
        driver.speak_for(samples, peak);
        driver.send(InputKind::StopTurn);
        let expected = if accepted {
            "completed(1,)"
        } else {
            "cancelled(1,Policy)"
        };
        assert_eq!(driver.trace()[2], expected, "{samples} samples at {peak}");
    }
}

#[test]
fn a_take_failing_both_gates_reports_its_duration() {
    let mut driver = Driver::new(CAPTURE_ONLY, SessionPolicy::default());
    driver.start(false);
    driver.speak_for(1_600, 0.0);
    let stopped = driver.send(InputKind::StopTurn);
    assert!(stopped.contains(&Effect::Emit(EngineEvent::TurnCancelled {
        turn: TurnId(1),
        reason: CancelReason::Policy,
        verdict: Some(PolicyVerdict::TooShort {
            seconds: 0.1,
            minimum: 0.3,
        }),
    })));
}

#[test]
fn an_early_streaming_outcome_waits_for_stop_and_then_ends_the_turn() {
    for (end, expected) in [
        (EarlyEnd::Failure(unauthorized()), "failed(1,http-401)"),
        (EarlyEnd::NoFinal, "failed(1,stt-no-final)"),
        (EarlyEnd::ProviderCancellation, "failed(1,stt-cancelled)"),
        (EarlyEnd::Final, "completed(1,early)"),
    ] {
        let mut driver = Driver::new(STREAMING, SessionPolicy::default());
        driver.start(true);
        driver.speak_for(16_000, 0.5);
        assert_eq!(trace(&end_stt(&mut driver, end)), Vec::<String>::new());
        driver.send(InputKind::StopTurn);
        assert_eq!(
            driver.trace(),
            ["started(1)", "Capturing", expected, "Idle"]
        );
    }
}

#[test]
fn a_gated_take_discards_its_early_streaming_failure() {
    let mut driver = Driver::new(STREAMING, SessionPolicy::default());
    driver.start(true);
    driver.speak_for(16_000, 0.0001);
    end_stt(&mut driver, EarlyEnd::Failure(unauthorized()));
    driver.send(InputKind::StopTurn);
    assert_eq!(
        driver.trace(),
        ["started(1)", "Capturing", "cancelled(1,Policy)", "Idle"]
    );
}

#[test]
fn audio_stops_flowing_to_an_engine_that_already_ended() {
    let mut driver = Driver::new(STREAMING, SessionPolicy::default());
    driver.start(true);
    assert!(driver.speak_for(16_000, 0.5).contains(&Effect::AdmitAudio {
        to_take: false,
        to_stt: true,
    }));
    end_stt(&mut driver, EarlyEnd::NoFinal);
    assert!(driver.speak_for(16_000, 0.5).contains(&Effect::AdmitAudio {
        to_take: false,
        to_stt: false,
    }));
}

#[test]
fn late_outcomes_end_a_transcribing_turn() {
    for (capabilities, end, expected) in [
        (
            STREAMING,
            EarlyEnd::Failure(unauthorized()),
            "failed(1,http-401)",
        ),
        (
            BATCH,
            EarlyEnd::ProviderCancellation,
            "failed(1,stt-cancelled)",
        ),
        (BATCH, EarlyEnd::NoFinal, "failed(1,stt-no-final)"),
        (BATCH, EarlyEnd::Final, "completed(1,early)"),
    ] {
        let mut driver = Driver::new(capabilities, SessionPolicy::default());
        driver.start(true);
        driver.speak_for(16_000, 0.5);
        driver.send(InputKind::StopTurn);
        end_stt(&mut driver, end);
        assert_eq!(
            driver.trace(),
            ["started(1)", "Capturing", "Transcribing", expected, "Idle"]
        );
    }
}

#[test]
fn partial_results_are_published_before_the_final() {
    let mut driver = Driver::new(STREAMING, SessionPolicy::default());
    driver.start(true);
    driver.speak_for(16_000, 0.5);
    let stt = driver.stt();
    driver.send(InputKind::SttResult {
        stt,
        transcript: Transcript::new("hel", TranscriptState::Preview),
    });
    driver.send(InputKind::StopTurn);
    driver.send(InputKind::SttResult {
        stt,
        transcript: final_text("hello"),
    });
    driver.send(InputKind::SttEnded { stt });
    assert_eq!(
        driver.trace(),
        [
            "started(1)",
            "Capturing",
            "partial(1,hel)",
            "Transcribing",
            "completed(1,hello)",
            "Idle",
        ]
    );
}

#[test]
fn a_failure_after_the_final_result_fails_the_turn() {
    let mut driver = Driver::new(BATCH, SessionPolicy::default());
    driver.start(true);
    driver.speak_for(16_000, 0.5);
    driver.send(InputKind::StopTurn);
    let stt = driver.stt();
    driver.send(InputKind::SttResult {
        stt,
        transcript: final_text("unreliable"),
    });
    driver.send(InputKind::SttFailed {
        stt,
        failure: unauthorized(),
    });
    assert_eq!(driver.trace()[3], "failed(1,http-401)");
}

#[test]
fn a_superseded_turn_cannot_affect_its_successor() {
    for capabilities in [BATCH, STREAMING] {
        let mut driver = Driver::new(capabilities, SessionPolicy::default());
        driver.start(true);
        driver.speak_for(16_000, 0.5);
        driver.send(InputKind::StopTurn);
        let (stale_capture, stale_stt) = (driver.capture(), driver.stt());
        let stale_timeout = driver.timer(120.0);
        driver.start(true);

        for stale in [
            InputKind::SttFailed {
                stt: stale_stt,
                failure: dead_model(),
            },
            InputKind::SttResult {
                stt: stale_stt,
                transcript: final_text("stale"),
            },
            InputKind::SttEnded { stt: stale_stt },
            InputKind::TimerFired {
                timer: stale_timeout,
            },
            InputKind::CaptureEnded {
                capture: stale_capture,
            },
            InputKind::Audio {
                capture: stale_capture,
                stats: ChunkStats {
                    sample_count: 16_000,
                    rms: 1.0,
                    peak: 1.0,
                },
            },
        ] {
            assert_eq!(driver.send(stale.clone()), [], "{stale:?}");
        }
        driver.send(InputKind::StopTurn);
        assert_eq!(
            driver.trace(),
            [
                "started(1)",
                "Capturing",
                "Transcribing",
                "cancelled(1,Superseded)",
                "Idle",
                "started(2)",
                "Capturing",
                "cancelled(2,Policy)",
                "Idle",
            ]
        );
    }
}

#[test]
fn a_fatal_streaming_failure_ends_the_turn_and_the_session_at_once() {
    let mut driver = Driver::new(STREAMING, SessionPolicy::default());
    driver.start(true);
    driver.speak_for(16_000, 0.5);
    let ended = end_stt(&mut driver, EarlyEnd::Failure(dead_model()));
    assert_eq!(
        trace(&ended),
        ["failed(1,model-dead)", "Idle", "error(model-dead)", "Error"]
    );
    assert_eq!(
        ended[ended.len() - 2..],
        [Effect::ReleaseModules, Effect::FinishEvents]
    );
    let refused = driver
        .try_send(InputKind::StopTurn)
        .expect_err("a closed session refuses commands");
    assert_eq!(refused.code, "session-closed");
}

#[test]
fn a_failed_capture_is_announced_before_it_fails() {
    for (failure, expected) in [
        (
            EngineFailure::recoverable(ModuleKind::AudioInput, "mic-denied", "synthetic"),
            vec!["started(1)", "Capturing", "failed(1,mic-denied)", "Idle"],
        ),
        (
            EngineFailure::fatal(ModuleKind::AudioInput, "graph-dead", "synthetic"),
            vec![
                "started(1)",
                "Capturing",
                "failed(1,graph-dead)",
                "Idle",
                "error(graph-dead)",
                "Error",
            ],
        ),
    ] {
        let mut driver = Driver::new(CAPTURE_ONLY, SessionPolicy::default());
        driver.start(false);
        let capture = driver.capture();
        driver.send(InputKind::CaptureFailed { capture, failure });
        assert_eq!(driver.trace(), expected);
    }
}

#[test]
fn the_take_ceiling_applies_the_same_gate_as_stop() {
    for (peak, expected) in [(0.5, "completed(1,)"), (0.001, "cancelled(1,Policy)")] {
        let mut driver = Driver::new(CAPTURE_ONLY, SessionPolicy::default());
        driver.start(false);
        driver.speak_for(16_000, peak);
        let timer = driver.timer(300.0);
        driver.send(InputKind::TimerFired { timer });
        assert_eq!(driver.trace()[2], expected);
    }
}

#[test]
fn the_stt_watchdog_grows_with_the_take_and_cancels_the_engine() {
    let mut driver = Driver::new(
        BATCH,
        SessionPolicy {
            stt_timeout_seconds: 10.0,
            stt_timeout_audio_span_seconds: 60.0,
            ..SessionPolicy::default()
        },
    );
    driver.start(true);
    driver.speak_for(16_000 * 61, 0.5);
    driver.send(InputKind::StopTurn);
    let (timer, stt) = (driver.timer(20.0), driver.stt());
    let fired = driver.send(InputKind::TimerFired { timer });
    assert!(fired.contains(&Effect::CancelStt { stt }));
    assert_eq!(trace(&fired), ["failed(1,stt-timeout)", "Idle"]);
}

#[test]
fn stall_reports_repeat_until_the_turn_ends() {
    let mut driver = Driver::new(
        BATCH,
        SessionPolicy {
            stall_report_seconds: 5.0,
            ..SessionPolicy::default()
        },
    );
    driver.start(true);
    driver.speak_for(16_000, 0.5);
    driver.milliseconds = 1_000;
    driver.send(InputKind::StopTurn);
    let first = driver.timer(5.0);
    driver.milliseconds = 6_000;
    let reported = driver.send(InputKind::TimerFired { timer: first });
    assert!(reported.iter().any(|effect| matches!(
        effect,
        Effect::Emit(EngineEvent::TurnProgress { elapsed_seconds, .. }) if *elapsed_seconds == 5.0
    )));
    let second = driver.timer(5.0);
    assert_ne!(first, second);
    let cancelled = driver.send(InputKind::CancelTurn {
        reason: CancelReason::User,
    });
    assert!(cancelled.contains(&Effect::CancelTimer { timer: second }));
    assert_eq!(driver.send(InputKind::TimerFired { timer: second }), []);
}

#[test]
fn levels_report_on_the_sample_that_completes_the_interval() {
    let mut driver = Driver::new(CAPTURE_ONLY, SessionPolicy::default());
    driver.start(false);
    let mut reports = |samples| {
        driver
            .speak_for(samples, 0.5)
            .iter()
            .any(|effect| matches!(effect, Effect::Emit(EngineEvent::AudioLevel { .. })))
    };
    assert_eq!(
        [reports(1), reports(3_199), reports(1)],
        [true, false, true]
    );
}

#[test]
fn missing_modules_refuse_a_start_without_touching_the_live_turn() {
    let mut driver = Driver::new(CAPTURE_ONLY, SessionPolicy::default());
    driver.start(false);
    assert_eq!(
        driver.start(true),
        [Effect::Emit(EngineEvent::CapabilityMissing {
            module: ModuleKind::Stt,
            command: "turn.start",
        })]
    );
    driver.speak_for(16_000, 0.5);
    driver.send(InputKind::StopTurn);
    assert_eq!(driver.trace()[2], "completed(1,)");
}

#[test]
fn speaking_needs_both_a_voice_and_an_output() {
    let missing = |module| {
        [Effect::Emit(EngineEvent::CapabilityMissing {
            module,
            command: "speak",
        })]
    };
    let without_voice = Capabilities {
        tts: false,
        ..MIXED
    };
    let without_output = Capabilities {
        audio_output: false,
        ..MIXED
    };
    for (capabilities, expected) in [
        (CAPTURE_ONLY, missing(ModuleKind::Tts)),
        (without_voice, missing(ModuleKind::Tts)),
        (without_output, missing(ModuleKind::AudioOutput)),
        (MIXED, [Effect::UseSpeech]),
    ] {
        let mut driver = Driver::new(capabilities, SessionPolicy::default());
        assert_eq!(driver.send(InputKind::Speak), expected, "{capabilities:?}");
    }
}

#[test]
fn an_accepted_policy_reaches_assembled_speech_and_a_refused_one_does_not() {
    let invalid = SessionPolicy {
        min_take_seconds: f64::NAN,
        ..SessionPolicy::default()
    };
    let mut mixed = Driver::new(MIXED, SessionPolicy::default());
    assert_eq!(
        mixed.send(InputKind::Configure(SessionPolicy::default())),
        [Effect::UseSpeech]
    );
    assert_eq!(
        trace(&mixed.send(InputKind::Configure(invalid))),
        ["error(invalid-value)"]
    );
    assert!(!mixed.effects[1..].contains(&Effect::UseSpeech));

    let mut silent = Driver::new(CAPTURE_ONLY, SessionPolicy::default());
    assert_eq!(
        silent.send(InputKind::Configure(SessionPolicy::default())),
        []
    );
}

#[test]
fn fatal_speech_ends_the_live_turn_and_the_session_once() {
    let dead_voice = || InputKind::SpeechFailed {
        failure: EngineFailure::fatal(ModuleKind::Tts, "voice-dead", "synthetic fatal failure"),
    };
    let policy = SessionPolicy {
        retain_take_audio: true,
        ..SessionPolicy::default()
    };
    let mut driver = Driver::new(MIXED, policy);
    driver.start(true);
    driver.speak_for(16_000, 0.5);
    let (capture, stt) = (driver.capture(), driver.stt());
    let failed = driver.send(dead_voice());
    assert!(failed.contains(&Effect::StopCapture { capture }));
    assert!(failed.contains(&Effect::CancelStt { stt }));
    assert!(failed.contains(&Effect::RetainTake { turn: TurnId(1) }));
    assert_eq!(
        trace(&failed),
        ["failed(1,voice-dead)", "Idle", "error(voice-dead)", "Error"]
    );
    assert_eq!(
        failed[failed.len() - 2..],
        [Effect::ReleaseModules, Effect::FinishEvents]
    );
    assert_eq!(driver.send(dead_voice()), []);

    let mut idle = Driver::new(MIXED, policy);
    assert_eq!(
        trace(&idle.send(dead_voice())),
        ["error(voice-dead)", "Error"]
    );
}

#[test]
fn an_invalid_policy_is_refused_and_the_previous_one_kept() {
    let invalid = SessionPolicy {
        min_take_seconds: f64::NAN,
        ..SessionPolicy::default()
    };
    assert!(Session::new(CAPTURE_ONLY, invalid).is_err());

    let mut driver = Driver::new(CAPTURE_ONLY, SessionPolicy::default());
    let refused = driver.send(InputKind::Configure(invalid));
    assert_eq!(trace(&refused), ["error(invalid-value)"]);
    driver.start(false);
    driver.speak_for(4_799, 0.5);
    driver.send(InputKind::StopTurn);
    assert_eq!(driver.trace()[3], "cancelled(1,Policy)");
}

#[test]
fn shutdown_cancels_the_live_turn_once_and_stays_closed() {
    let mut driver = Driver::new(BATCH, SessionPolicy::default());
    driver.start(true);
    driver.speak_for(16_000, 0.5);
    driver.send(InputKind::StopTurn);
    let stt = driver.stt();
    driver.send(InputKind::Shutdown);
    assert_eq!(driver.send(InputKind::SttEnded { stt }), []);
    assert_eq!(driver.send(InputKind::Shutdown), []);
    assert_eq!(
        driver.trace(),
        [
            "started(1)",
            "Capturing",
            "Transcribing",
            "cancelled(1,User)",
            "Idle",
        ]
    );
    let releases = driver
        .effects
        .iter()
        .filter(|effect| **effect == Effect::ReleaseModules)
        .count();
    assert_eq!(releases, 1);
}

#[test]
fn a_panic_settles_the_announced_turn_and_keeps_permitted_audio() {
    for (retain, kept) in [
        (true, Effect::RetainTake { turn: TurnId(1) }),
        (false, Effect::DiscardTake),
    ] {
        let mut driver = Driver::new(
            CAPTURE_ONLY,
            SessionPolicy {
                retain_take_audio: retain,
                ..SessionPolicy::default()
            },
        );
        driver.start(false);
        let settled = driver.session.ledger().settle_after_panic();
        assert_eq!(settled[0], kept);
        assert_eq!(
            trace(&settled),
            [
                "failed(1,session-poisoned)",
                "error(session-poisoned)",
                "Error"
            ]
        );
        driver.send(InputKind::Shutdown);
        assert_eq!(driver.session.ledger().settle_after_panic(), []);
    }
}

#[test]
fn an_idle_session_publishes_each_state_only_when_it_changes() {
    let mut driver = Driver::new(CAPTURE_ONLY, SessionPolicy::default());
    driver.send(InputKind::CancelTurn {
        reason: CancelReason::User,
    });
    driver.send(InputKind::StopTurn);
    assert_eq!(driver.effects, []);
    assert_eq!(
        driver.send(InputKind::Shutdown),
        [
            Effect::ReleaseModules,
            Effect::Emit(EngineEvent::SessionState(SessionState::Idle)),
            Effect::FinishEvents,
        ]
    );
}
