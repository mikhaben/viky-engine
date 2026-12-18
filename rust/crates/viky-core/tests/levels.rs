use viky_core::{
    CancelReason, Capabilities, ChunkStats, Effect, EngineEvent, HostTime, Input, InputKind,
    OperationId, PolicyVerdict, Session, SessionPolicy, TurnOrigin,
};

const ADMIT_CAPTURE: Effect = Effect::AdmitAudio {
    to_take: true,
    to_stt: false,
};

#[test]
fn finite_pcm_measures_silence_and_preserves_nonzero_amplitudes() {
    for amplitude in [0.0, 1.0 / 8_388_608.0, f32::from_bits(1), f32::MAX] {
        let stats = ChunkStats::measure(&[amplitude, -amplitude]);
        assert_eq!(
            stats,
            ChunkStats {
                sample_count: 2,
                rms: amplitude,
                peak: amplitude,
            }
        );
    }
}

#[test]
fn invalid_pcm_keeps_sample_time_without_moving_the_meter_slot() {
    let (mut session, capture) = start_capture();
    assert_eq!(
        step(
            &mut session,
            InputKind::Audio {
                capture,
                stats: ChunkStats::measure(&[0.0; 1_600]),
            },
        ),
        [
            ADMIT_CAPTURE,
            Effect::Emit(EngineEvent::AudioLevel {
                rms: 0.0,
                peak: 0.0,
            }),
        ]
    );

    let mut invalid_pcm = [0.0; 3_199];
    invalid_pcm[0] = f32::NAN;
    assert_eq!(
        step(
            &mut session,
            InputKind::Audio {
                capture,
                stats: ChunkStats::measure(&invalid_pcm),
            },
        ),
        [ADMIT_CAPTURE]
    );
    assert_eq!(
        step(
            &mut session,
            InputKind::Audio {
                capture,
                stats: ChunkStats::measure(&[f32::INFINITY]),
            },
        ),
        [ADMIT_CAPTURE]
    );

    let quiet = 1.0 / 8_388_608.0;
    assert_eq!(
        step(
            &mut session,
            InputKind::Audio {
                capture,
                stats: ChunkStats::measure(&[quiet]),
            },
        ),
        [
            ADMIT_CAPTURE,
            Effect::Emit(EngineEvent::AudioLevel {
                rms: quiet,
                peak: quiet,
            }),
        ]
    );
    let stopped = step(&mut session, InputKind::StopTurn);
    assert!(stopped.iter().any(|effect| matches!(
        effect,
        Effect::Emit(EngineEvent::TurnCancelled {
            reason: CancelReason::Policy,
            verdict: Some(PolicyVerdict::TooQuiet { .. }),
            ..
        })
    )));
}

#[test]
fn invalid_host_measurements_cannot_satisfy_the_peak_gate() {
    for invalid in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY, -1.0] {
        for (rms, peak) in [(invalid, 0.5), (0.5, invalid)] {
            let (mut session, capture) = start_capture();
            assert_eq!(
                step(
                    &mut session,
                    InputKind::Audio {
                        capture,
                        stats: ChunkStats {
                            sample_count: 4_800,
                            rms,
                            peak,
                        },
                    },
                ),
                [ADMIT_CAPTURE],
                "rms={rms}, peak={peak}"
            );
            let stopped = step(&mut session, InputKind::StopTurn);
            assert!(stopped.iter().any(|effect| matches!(
                effect,
                Effect::Emit(EngineEvent::TurnCancelled {
                    reason: CancelReason::Policy,
                    verdict: Some(PolicyVerdict::TooQuiet { .. }),
                    ..
                })
            )));
        }
    }
}

fn start_capture() -> (Session, OperationId) {
    let mut session = Session::new(
        Capabilities {
            audio_input: true,
            ..Capabilities::default()
        },
        SessionPolicy::default(),
    )
    .expect("the default policy is valid");
    let capture = step(
        &mut session,
        InputKind::StartTurn {
            origin: TurnOrigin::Human,
            transcribe: false,
        },
    )
    .into_iter()
    .find_map(|effect| match effect {
        Effect::StartCapture { capture } => Some(capture),
        _ => None,
    })
    .expect("the session issued a capture operation");
    (session, capture)
}

fn step(session: &mut Session, kind: InputKind) -> Vec<Effect> {
    session
        .step(Input {
            at: HostTime { nanoseconds: 0 },
            kind,
        })
        .expect("the session is open")
}
