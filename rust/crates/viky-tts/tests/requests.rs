#![forbid(unsafe_code)]

use viky_tts::{
    AdapterId, AfterFlush, Effect, EndReason, Failure, FailureModule, HostTime, Input, InputKind,
    RequestId, RunEvent, RunId, SpeakMode, SpeechEvent, SpeechPolicy, SpeechQueue, SpeechRequest,
    code,
};

const RATE: f64 = 24_000.0;

struct Host {
    queue: SpeechQueue,
    now: u64,
}

impl Host {
    fn new(queue_limit: i64) -> Self {
        Self::with_level_interval(queue_limit, 0.0)
    }

    fn with_level_interval(queue_limit: i64, seconds: f64) -> Self {
        let policy = SpeechPolicy::new(queue_limit, seconds).expect("the policy is valid");
        Self {
            queue: SpeechQueue::new(policy),
            now: 0,
        }
    }

    fn send(&mut self, kind: InputKind) -> Vec<Effect> {
        self.now += 1_000_000;
        self.queue.step(Input {
            at: HostTime {
                nanoseconds: self.now,
            },
            kind,
        })
    }

    fn speak(&mut self, id: &str, adapter: u64, mode: SpeakMode) -> Vec<Effect> {
        self.send(InputKind::Speak {
            request: SpeechRequest {
                id: request(id),
                adapter: AdapterId(adapter),
                text: format!("text of {id}"),
                voice: None,
            },
            mode,
        })
    }

    fn run(&mut self, run: u64, event: RunEvent) -> Vec<Effect> {
        self.send(InputKind::Run {
            run: RunId(run),
            event,
        })
    }

    fn play(&mut self, run: u64) {
        self.run(run, chunk());
        self.run(run, RunEvent::OutputOpened);
        self.run(run, RunEvent::ChunkEnqueued);
    }

    fn finish(&mut self, run: u64) -> Vec<Effect> {
        self.run(run, RunEvent::SynthesisEnded);
        self.run(
            run,
            RunEvent::PlaybackFinished {
                played_seconds: 1.0,
            },
        )
    }
}

fn request(id: &str) -> RequestId {
    RequestId(id.to_owned())
}

fn chunk() -> RunEvent {
    RunEvent::ChunkReady {
        frames: 480,
        sample_rate: RATE,
    }
}

fn failure(code: &'static str) -> Failure {
    Failure::recoverable(FailureModule::AudioOutput, code, "the test output refused")
}

fn summary(effects: &[Effect]) -> Vec<String> {
    effects.iter().map(describe).collect()
}

fn describe(effect: &Effect) -> String {
    match effect {
        Effect::Emit(event) => match event {
            SpeechEvent::SpeakingChanged { speaking } => format!("speaking {speaking}"),
            SpeechEvent::Refused { request, failure } => {
                format!("refused {} {}", request.0, failure.code)
            }
            SpeechEvent::Scheduled { request, ahead, .. } => {
                format!("scheduled {} {ahead}", request.0)
            }
            SpeechEvent::Started { request, .. } => format!("started {}", request.0),
            SpeechEvent::OutputOpened { request, .. } => format!("opened {}", request.0),
            SpeechEvent::FirstFrameRendered { request, .. } => format!("rendered {}", request.0),
            SpeechEvent::OutputLevel { peak, .. } => format!("level {peak}"),
            SpeechEvent::Ended {
                request,
                reason,
                played_seconds,
                ..
            } => format!("ended {} {} {played_seconds}", request.0, spell(reason)),
            SpeechEvent::EngineError { failure } => format!("error {}", failure.code),
        },
        Effect::BeginSynthesis { run, request } => {
            format!("synthesize {} on {}", run.0, request.adapter.0)
        }
        Effect::PullChunk { run } => format!("pull {}", run.0),
        Effect::CancelSynthesis { run, adapter, .. } => {
            format!("cancel {} on {}", run.0, adapter.0)
        }
        Effect::OpenOutput { run, .. } => format!("open {}", run.0),
        Effect::EnqueueChunk { run } => format!("enqueue {}", run.0),
        Effect::FinishOutput { run } => format!("finish {}", run.0),
        Effect::FlushOutput { run, then } => match then {
            AfterFlush::KeepDevice => format!("flush {}", run.0),
            AfterFlush::StopDevice => format!("flush {} and stop", run.0),
        },
        Effect::StopOutput => "stop".to_owned(),
        Effect::FinishEvents => "finish events".to_owned(),
    }
}

fn spell(reason: &EndReason) -> String {
    match reason {
        EndReason::Finished => "finished".to_owned(),
        EndReason::Cancelled => "cancelled".to_owned(),
        EndReason::Failed(failure) => failure.code.to_string(),
    }
}

#[test]
fn one_request_moves_from_scheduled_to_finished_in_order() {
    let mut host = Host::new(1);
    assert_eq!(
        summary(&host.speak("a", 7, SpeakMode::Enqueue)),
        [
            "scheduled a 0",
            "speaking true",
            "started a",
            "synthesize 1 on 7"
        ]
    );
    assert_eq!(summary(&host.run(1, chunk())), ["open 1"]);
    assert_eq!(
        summary(&host.run(1, RunEvent::OutputOpened)),
        ["opened a", "enqueue 1"]
    );
    assert_eq!(summary(&host.run(1, RunEvent::ChunkEnqueued)), ["pull 1"]);
    assert_eq!(
        summary(&host.run(1, RunEvent::FirstFrameObserved)),
        ["rendered a"]
    );
    assert_eq!(
        summary(&host.run(
            1,
            RunEvent::LevelMeasured {
                rms: 0.1,
                peak: 0.5
            }
        )),
        ["level 0.5"]
    );
    assert_eq!(
        summary(&host.run(1, RunEvent::SynthesisEnded)),
        ["finish 1"]
    );
    assert_eq!(
        summary(&host.run(
            1,
            RunEvent::PlaybackFinished {
                played_seconds: 1.0
            }
        )),
        ["ended a finished 1", "speaking false"]
    );
}

#[test]
fn queued_requests_keep_the_adapter_they_were_given() {
    let mut host = Host::new(2);
    host.speak("local", 1, SpeakMode::Enqueue);
    assert_eq!(
        summary(&host.speak("cloud", 2, SpeakMode::Enqueue)),
        ["scheduled cloud 1"]
    );
    host.play(1);
    assert_eq!(
        summary(&host.finish(1)),
        [
            "ended local finished 1",
            "started cloud",
            "synthesize 2 on 2"
        ]
    );
}

#[test]
fn a_cancelled_open_is_flushed_before_the_next_request_starts() {
    let mut host = Host::new(1);
    host.speak("a", 1, SpeakMode::Enqueue);
    host.run(1, chunk());
    assert_eq!(
        summary(&host.speak("b", 2, SpeakMode::Interrupt)),
        ["cancel 1 on 1", "scheduled b 0"]
    );
    assert_eq!(summary(&host.run(1, RunEvent::OutputOpened)), ["flush 1"]);
    assert_eq!(
        summary(&host.run(
            1,
            RunEvent::Flushed {
                played_seconds: 0.0
            }
        )),
        ["ended a cancelled 0", "started b", "synthesize 2 on 2"]
    );
}

#[test]
fn a_failure_after_opening_stops_the_device_and_reports_the_played_prefix() {
    let mut host = Host::new(1);
    host.speak("a", 1, SpeakMode::Enqueue);
    host.play(1);
    host.run(1, chunk());
    assert_eq!(
        summary(&host.run(1, RunEvent::EnqueueFailed(failure("device-gone")))),
        ["flush 1 and stop", "cancel 1 on 1"]
    );
    assert_eq!(
        summary(&host.run(
            1,
            RunEvent::Flushed {
                played_seconds: 0.4
            }
        )),
        ["ended a device-gone 0.4", "speaking false"]
    );
}

#[test]
fn a_failed_open_ends_the_request_without_a_flush() {
    let mut host = Host::new(1);
    host.speak("a", 1, SpeakMode::Enqueue);
    host.run(1, chunk());
    assert_eq!(
        summary(&host.run(1, RunEvent::OutputOpenFailed(failure("no-device")))),
        ["cancel 1 on 1", "ended a no-device 0", "speaking false"]
    );
}

#[test]
fn a_provider_that_yields_nothing_is_a_failure() {
    let mut host = Host::new(1);
    host.speak("a", 1, SpeakMode::Enqueue);
    let silent = RunEvent::ChunkReady {
        frames: 0,
        sample_rate: RATE,
    };
    assert_eq!(summary(&host.run(1, silent)), ["pull 1"]);
    assert_eq!(
        summary(&host.run(1, RunEvent::SynthesisEnded)),
        [
            format!("ended a {} 0", code::NO_UTTERANCE),
            "speaking false".to_owned()
        ]
    );
}

#[test]
fn a_rate_change_inside_one_request_is_refused() {
    let mut host = Host::new(1);
    host.speak("a", 1, SpeakMode::Enqueue);
    host.play(1);
    let faster = RunEvent::ChunkReady {
        frames: 480,
        sample_rate: 48_000.0,
    };
    assert_eq!(
        summary(&host.run(1, faster)),
        ["flush 1 and stop", "cancel 1 on 1"]
    );
    let ended = host.run(
        1,
        RunEvent::Flushed {
            played_seconds: 0.0,
        },
    );
    assert_eq!(
        summary(&ended)[0],
        format!("ended a {} 0", code::OUTPUT_RATE_MISMATCH)
    );
}

#[test]
fn an_unusable_rate_never_opens_the_device() {
    for sample_rate in [0.0, -1.0, f64::NAN, f64::INFINITY] {
        let mut host = Host::new(1);
        host.speak("a", 1, SpeakMode::Enqueue);
        let effects = host.run(
            1,
            RunEvent::ChunkReady {
                frames: 1,
                sample_rate,
            },
        );
        assert_eq!(
            summary(&effects),
            [
                "cancel 1 on 1".to_owned(),
                format!("ended a {} 0", code::OUTPUT_RATE),
                "speaking false".to_owned()
            ]
        );
    }
}

#[test]
fn cancelling_a_queued_request_ends_it_without_a_start() {
    let mut host = Host::new(2);
    host.speak("a", 1, SpeakMode::Enqueue);
    host.speak("b", 1, SpeakMode::Enqueue);
    let cancel = InputKind::Cancel {
        request: request("b"),
    };
    assert_eq!(summary(&host.send(cancel.clone())), ["ended b cancelled 0"]);
    assert!(host.send(cancel).is_empty());
}

#[test]
fn late_work_from_a_cancelled_run_cannot_touch_the_run_that_reuses_its_id() {
    let mut host = Host::new(1);
    host.speak("a", 1, SpeakMode::Enqueue);
    assert_eq!(
        summary(&host.send(InputKind::CancelAll)),
        ["cancel 1 on 1", "ended a cancelled 0", "speaking false"]
    );
    host.speak("a", 2, SpeakMode::Enqueue);
    assert!(host.run(1, chunk()).is_empty());
    assert!(host.run(1, RunEvent::SynthesisEnded).is_empty());
    assert_eq!(summary(&host.run(2, chunk())), ["open 2"]);
}

#[test]
fn a_live_id_is_refused_without_disturbing_its_owner() {
    let mut host = Host::new(1);
    host.speak("a", 1, SpeakMode::Enqueue);
    for mode in [SpeakMode::Enqueue, SpeakMode::Interrupt] {
        assert_eq!(
            summary(&host.speak("a", 2, mode)),
            [format!("refused a {}", code::REQUEST_DUPLICATE)]
        );
    }
    assert_eq!(summary(&host.run(1, chunk())), ["open 1"]);
}

#[test]
fn the_limit_counts_waiting_requests_and_an_interrupt_ignores_it() {
    let mut host = Host::new(1);
    host.speak("playing", 1, SpeakMode::Enqueue);
    host.speak("waiting", 1, SpeakMode::Enqueue);
    assert_eq!(
        summary(&host.speak("late", 1, SpeakMode::Enqueue)),
        [format!("refused late {}", code::QUEUE_FULL)]
    );
    assert_eq!(
        summary(&host.speak("urgent", 1, SpeakMode::Interrupt)),
        [
            "ended waiting cancelled 0",
            "cancel 1 on 1",
            "ended playing cancelled 0",
            "scheduled urgent 0",
            "started urgent",
            "synthesize 3 on 1"
        ]
    );
}

#[test]
fn a_capture_hold_lets_speech_finish_and_delays_the_next_start() {
    let mut host = Host::new(2);
    host.speak("a", 1, SpeakMode::Enqueue);
    host.play(1);
    assert!(host.send(InputKind::HoldForCapture).is_empty());
    host.speak("b", 1, SpeakMode::Enqueue);
    assert_eq!(
        summary(&host.finish(1)),
        ["ended a finished 1", "speaking false"]
    );
    assert_eq!(
        summary(&host.send(InputKind::ReleaseCaptureHold)),
        ["speaking true", "started b", "synthesize 2 on 1"]
    );
}

#[test]
fn levels_are_throttled_and_never_claim_a_rendered_frame() {
    let mut host = Host::with_level_interval(1, 0.002);
    host.speak("a", 1, SpeakMode::Enqueue);
    let level = |peak| RunEvent::LevelMeasured { rms: peak, peak };
    assert!(host.run(1, level(1.0)).is_empty());
    host.play(1);
    assert_eq!(summary(&host.run(1, level(0.0))), ["level 0"]);
    assert!(host.run(1, level(0.5)).is_empty());
    assert_eq!(summary(&host.run(1, level(0.25))), ["level 0.25"]);
    assert!(host.run(1, level(f32::NAN)).is_empty());
}

#[test]
fn an_observed_frame_is_reported_once_and_only_for_its_live_utterance() {
    let mut host = Host::new(1);
    host.speak("a", 1, SpeakMode::Enqueue);
    assert!(host.run(1, RunEvent::FirstFrameObserved).is_empty());
    host.play(1);
    host.run(1, RunEvent::SynthesisEnded);
    assert_eq!(
        summary(&host.run(1, RunEvent::FirstFrameObserved)),
        ["rendered a"]
    );
    assert!(host.run(1, RunEvent::FirstFrameObserved).is_empty());
    host.speak("b", 1, SpeakMode::Interrupt);
    host.run(
        1,
        RunEvent::PlaybackFinished {
            played_seconds: 1.0,
        },
    );
    host.run(
        1,
        RunEvent::Flushed {
            played_seconds: 0.0,
        },
    );
    host.play(2);
    assert!(host.run(1, RunEvent::FirstFrameObserved).is_empty());
    host.send(InputKind::CancelAll);
    assert_eq!(
        summary(&host.run(2, RunEvent::FirstFrameObserved)),
        ["rendered b"]
    );
}

#[test]
fn a_fatal_failure_survives_a_cancel_and_closes_the_queue() {
    let mut host = Host::new(2);
    host.speak("a", 1, SpeakMode::Enqueue);
    host.speak("b", 1, SpeakMode::Enqueue);
    host.play(1);
    let fatal = Failure::fatal(FailureModule::Tts, "engine-gone", "the engine is gone");
    host.run(1, RunEvent::SynthesisFailed(fatal));
    assert_eq!(
        summary(&host.send(InputKind::CancelAll)),
        ["ended b cancelled 0"]
    );
    assert_eq!(
        summary(&host.run(
            1,
            RunEvent::Flushed {
                played_seconds: 0.0
            }
        )),
        [
            "ended a engine-gone 0",
            "error engine-gone",
            "stop",
            "speaking false",
            "finish events"
        ]
    );
    assert_eq!(
        summary(&host.speak("c", 1, SpeakMode::Enqueue)),
        [format!("refused c {}", code::SESSION_CLOSED)]
    );
}

#[test]
fn shutdown_waits_for_the_flush_and_terminate_does_not() {
    let mut patient = Host::new(1);
    patient.speak("a", 1, SpeakMode::Enqueue);
    patient.play(1);
    assert_eq!(
        summary(&patient.send(InputKind::Shutdown)),
        ["flush 1", "cancel 1 on 1"]
    );
    assert_eq!(
        summary(&patient.run(
            1,
            RunEvent::Flushed {
                played_seconds: 0.25
            }
        )),
        [
            "ended a cancelled 0.25",
            "stop",
            "speaking false",
            "finish events"
        ]
    );
    assert!(patient.send(InputKind::Shutdown).is_empty());

    let mut abrupt = Host::new(1);
    abrupt.speak("a", 1, SpeakMode::Enqueue);
    abrupt.play(1);
    assert_eq!(
        summary(&abrupt.send(InputKind::Terminate)),
        [
            "cancel 1 on 1",
            "ended a cancelled 0",
            "stop",
            "speaking false",
            "finish events"
        ]
    );
}

#[test]
fn a_panic_settlement_ends_every_accepted_request_once() {
    let mut host = Host::new(2);
    host.speak("a", 4, SpeakMode::Enqueue);
    host.speak("b", 5, SpeakMode::Enqueue);
    let poisoned = code::SESSION_POISONED;
    assert_eq!(
        summary(&host.queue.ledger().settle_after_panic()),
        [
            "cancel 1 on 4".to_owned(),
            format!("ended a {poisoned} 0"),
            format!("ended b {poisoned} 0"),
            format!("error {poisoned}"),
            "stop".to_owned(),
            "speaking false".to_owned(),
            "finish events".to_owned()
        ]
    );
    host.send(InputKind::Terminate);
    assert!(host.queue.ledger().settle_after_panic().is_empty());
}

#[test]
fn a_policy_outside_its_range_names_the_value() {
    for (limit, interval) in [(0, 0.2), (-1, 0.2), (1, -0.1), (1, f64::NAN), (1, 86_401.0)] {
        let rejected = SpeechPolicy::new(limit, interval).expect_err("the policy is out of range");
        assert_eq!(rejected.code, code::INVALID_VALUE);
    }
}
