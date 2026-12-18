use super::{
    AttemptId, AttemptOutcome, CloudEffect, CloudTake, Completion, Failure, Hints, JITTER, RATE,
    Run, SpeechEvidence, WireDescriptor, answered, code, compatible, options, snapshot, spoken,
    transcribe,
};

const WINDOW_SECONDS: usize = 30;

fn groq_window(answer: impl FnMut(AttemptId) -> AttemptOutcome) -> Run {
    transcribe(
        compatible(WireDescriptor::groq()),
        snapshot(&Hints::default()),
        &vec![0.5; WINDOW_SECONDS * RATE as usize],
        options(),
        &SpeechEvidence::Unavailable,
        answer,
    )
}

fn rate_limited(retryable: Option<bool>, retry_after_seconds: f64) -> AttemptOutcome {
    AttemptOutcome::Refused(Failure {
        retryable,
        retry_after_seconds: Some(retry_after_seconds),
        ..Failure::new("http-429", "rate limited")
    })
}

#[test]
fn a_groq_window_retries_after_the_provider_wait_and_then_transcribes() {
    let run = groq_window(|attempt| match attempt.number {
        1 => rate_limited(Some(true), 20.0),
        _ => spoken(attempt),
    });

    assert_eq!(run.waits, [20.25]);
    assert_eq!(run.attempts(0), 2);
    assert_eq!(run.sends.len(), 2);
    assert_eq!(run.transcript().text, "p0");
    assert_eq!(run.transcript().segments, None);
    assert_eq!(run.released, [0]);
}

#[test]
fn a_groq_window_exhausts_the_existing_rate_limit_attempt_budget() {
    let run = groq_window(|_| answered(429, None, ""));

    assert_eq!(run.waits, [5.25, 15.25]);
    assert_eq!(run.attempts(0), 3);
    assert_eq!(run.failure().code, "http-429");
    assert_eq!(run.released, [0]);
}

#[test]
fn a_groq_window_keeps_other_failures_and_excessive_waits_single_attempt() {
    for (outcome, expected) in [
        (rate_limited(None, 20.0), "http-429"),
        (rate_limited(Some(false), 20.0), "http-429"),
        (rate_limited(Some(true), 60.5), "http-429"),
        (
            answered(429, Some("20"), r#"{"code":"insufficient_quota"}"#),
            "http-429",
        ),
        (answered(498, None, ""), "http-498"),
        (answered(503, None, ""), "http-503"),
        (
            AttemptOutcome::NotSent {
                detail: "offline".into(),
            },
            code::NETWORK,
        ),
        (
            AttemptOutcome::ConnectionLost {
                detail: "reset".into(),
            },
            code::NETWORK,
        ),
        (AttemptOutcome::TimedOut, code::TIMEOUT),
    ] {
        let run = groq_window(|_| outcome.clone());

        assert_eq!(run.sends.len(), 1, "{outcome:?}");
        assert!(run.waits.is_empty(), "{outcome:?}");
        assert_eq!(run.failure().code, expected);
    }
}

#[test]
fn cancelling_a_groq_window_in_backoff_discards_its_late_timer() {
    let (mut take, _) = CloudTake::start(
        compatible(WireDescriptor::groq()),
        snapshot(&Hints::default()),
        &vec![0.5; WINDOW_SECONDS * RATE as usize],
        RATE,
        options(),
    )
    .expect("the window is admissible");
    let attempt = AttemptId { part: 0, number: 1 };
    assert!(matches!(
        take.on_encoded(attempt, Ok(60_000)).as_slice(),
        [CloudEffect::Send { .. }]
    ));
    let wait = take.on_outcome(
        attempt,
        rate_limited(Some(true), 20.0),
        &SpeechEvidence::Unavailable,
        JITTER,
    );
    assert_eq!(
        wait,
        [CloudEffect::Wait {
            attempt,
            seconds: 20.25,
        }]
    );
    assert_eq!(
        take.cancel(),
        [
            CloudEffect::Abort { attempt },
            CloudEffect::ReleasePayload { part: 0 },
            CloudEffect::Finish(Completion::Cancelled),
        ]
    );
    assert!(take.on_wait_elapsed(attempt).is_empty());
}
