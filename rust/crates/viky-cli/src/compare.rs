mod streaming;

use std::error::Error;
use std::time::{Duration, Instant};

use viky_core::{
    CancelReason, EngineEvent, InputKind, SessionPolicy, SessionState, Transcript, TranscriptState,
    TurnId, TurnOrigin,
};

use crate::host::CaptureHost;
use streaming::StreamingHost;

type Outcome<T> = Result<T, Box<dyn Error>>;

const CHUNK_SIZE: usize = 4_000;
const TRIALS: usize = 8;
const TURN: TurnId = TurnId(1);
const LOCKED: &str = "alpha";
const FINAL: &str = "alpha beta gamma";
const PARTIALS: [(&str, TranscriptState); 3] = [
    ("alpha maybe", TranscriptState::Preview),
    (LOCKED, TranscriptState::Locked),
    ("alpha beta", TranscriptState::Preview),
];

#[derive(Clone, Copy, PartialEq, Eq)]
enum Case {
    CaptureOnly,
    Final,
    CancelAfterRelease,
}

impl Case {
    fn name(self) -> &'static str {
        match self {
            Self::CaptureOnly => "capture_only",
            Self::Final => "final",
            Self::CancelAfterRelease => "cancel_after_release",
        }
    }

    fn trace(self) -> &'static [&'static str] {
        match self {
            Self::CaptureOnly => &["started", "capturing", "completed"],
            Self::Final => &[
                "started",
                "capturing",
                "preview",
                "locked",
                "preview",
                "transcribing",
                "completed",
            ],
            Self::CancelAfterRelease => &[
                "started",
                "capturing",
                "preview",
                "locked",
                "preview",
                "transcribing",
                "cancelled",
            ],
        }
    }
}

pub(crate) fn run() -> Result<(), Box<dyn std::error::Error>> {
    println!(
        "backend=viky-core os={} arch={} route=synthetic_input fixture_recognizer=scripted language=en \
         sample_rate_hz=16000 session=fresh cache=uncontrolled timing_boundary=host_event_observation",
        std::env::consts::OS,
        std::env::consts::ARCH,
    );
    println!(
        "hardware_onset=unavailable approved_model_error_rate=unavailable first_rendered_sound=unavailable \
         hardware_cancellation_latency=unavailable production_delivery_latency=unavailable agreement_algorithm=unavailable"
    );

    let mut matched = true;
    for chunks in [2, 4] {
        let samples: Vec<_> = (0..chunks * CHUNK_SIZE)
            .map(|index| 0.25 + index as f32 / 65_536.0)
            .collect();
        for case in [Case::CaptureOnly, Case::Final, Case::CancelAfterRelease] {
            let label = format!("case={} samples={}", case.name(), samples.len());
            let mut timings = Vec::new();
            for trial in 1..=TRIALS {
                let label = format!("{label} trial={trial}");
                let observation = match case {
                    Case::CaptureOnly => capture_only(&samples),
                    Case::Final | Case::CancelAfterRelease => streaming_turn(case, &samples),
                };
                match observation {
                    Ok(observation) => {
                        if let Some(timing) = observation.report(&label, case, &samples) {
                            timings.push(timing);
                        } else {
                            matched = false;
                        }
                    }
                    Err(error) => {
                        println!("{label} fixture_error={error}");
                        matched = false;
                    }
                }
            }
            println!("{label} matched_trials={}/{TRIALS}", timings.len());
            let release_metric = match case {
                Case::CaptureOnly => "release_to_completed_ns",
                Case::Final | Case::CancelAfterRelease => "release_to_final_ns",
            };
            distribution(release_metric, &timings, |timing| {
                timing.release_to_completed
            });
            distribution("final_to_injected_delivery_ns", &timings, |timing| {
                timing.final_to_delivery
            });
            distribution("cancel_to_terminal_ns", &timings, |timing| {
                timing.cancel_to_terminal
            });
        }
    }
    match peak_rss_bytes() {
        Some(bytes) => println!("cli_process_peak_rss_bytes={bytes}"),
        None => println!("cli_process_peak_rss_bytes=unavailable"),
    }
    require(
        matched,
        "synthetic comparison diverged from fixture expectations",
    )
}

fn policy() -> SessionPolicy {
    SessionPolicy {
        retain_take_audio: true,
        level_event_interval: 0.0,
        max_take_seconds: 0.0,
        stt_timeout_seconds: 0.0,
        ..SessionPolicy::default()
    }
}

fn capture_only(samples: &[f32]) -> Outcome<Observation> {
    let mut host =
        CaptureHost::new(policy()).map_err(|_| "capture host rejected fixture policy")?;
    host.send(start(false))
        .map_err(|_| "capture host rejected start")?;
    for chunk in samples.chunks(CHUNK_SIZE) {
        host.capture(chunk)
            .map_err(|_| "capture host rejected audio")?;
    }
    let mut tap = EventTap::default();
    for event in host.drain_events() {
        tap.observe(event, None);
    }
    let released = Instant::now();
    host.send(InputKind::StopTurn)
        .map_err(|_| "capture host rejected stop")?;
    for event in host.drain_events() {
        tap.observe(event, None);
    }
    let terminals_before_shutdown = tap.terminals();
    let idle_before_shutdown = tap.is_idle();
    let retained = host.take_audio(TURN).map(|samples| samples.to_vec());
    host.send(InputKind::Shutdown)
        .map_err(|_| "capture host rejected shutdown")?;
    for event in host.drain_events() {
        tap.observe(event, None);
    }
    require(host.is_released(), "capture host did not shut down")?;
    Ok(Observation {
        tap,
        terminals_before_shutdown,
        idle_before_shutdown,
        retained,
        recognized: None,
        released,
        cancelled: None,
    })
}

fn streaming_turn(case: Case, samples: &[f32]) -> Outcome<Observation> {
    let mut host = StreamingHost::new(policy())?;
    host.send(start(true), &[])?;
    for chunk in samples.chunks(CHUNK_SIZE) {
        host.capture(chunk)?;
    }
    let released = Instant::now();
    host.send(InputKind::StopTurn, &[])?;
    let operation = host.finalizing()?;
    let cancelled = if case == Case::CancelAfterRelease {
        let at = Instant::now();
        host.send(
            InputKind::CancelTurn {
                reason: CancelReason::User,
            },
            &[],
        )?;
        Some(at)
    } else {
        None
    };
    let terminals_after_cancel = host.tap.terminals();
    let idle_after_cancel = host.tap.is_idle();
    host.finish(operation)?;
    let (terminals_before_shutdown, idle_before_shutdown) = if cancelled.is_some() {
        (terminals_after_cancel, idle_after_cancel)
    } else {
        (host.tap.terminals(), host.tap.is_idle())
    };
    host.send(InputKind::Shutdown, &[])?;
    host.observation(
        terminals_before_shutdown,
        idle_before_shutdown,
        released,
        cancelled,
    )
}

fn start(transcribe: bool) -> InputKind {
    InputKind::StartTurn {
        origin: TurnOrigin::Human,
        transcribe,
    }
}

fn localized(text: &str, state: TranscriptState) -> Transcript {
    let mut transcript = Transcript::new(text, state);
    transcript.language = Some("en".into());
    transcript
}

#[derive(Default)]
struct EventTap {
    events: Vec<ObservedEvent>,
    deliveries: Vec<(TurnId, Transcript)>,
}

impl EventTap {
    fn observe(&mut self, event: EngineEvent, deliver: Option<fn(&mut Self, TurnId, &Transcript)>) {
        let at = Instant::now();
        let delivered_at = match (&event, deliver) {
            (
                EngineEvent::TurnCompleted {
                    turn, transcript, ..
                },
                Some(deliver),
            ) => {
                deliver(self, *turn, transcript);
                Some(Instant::now())
            }
            _ => None,
        };
        self.events.push(ObservedEvent {
            event,
            at,
            delivered_at,
        });
    }

    fn terminals(&self) -> usize {
        self.events
            .iter()
            .filter(|event| event.is_terminal())
            .count()
    }

    fn is_idle(&self) -> bool {
        self.events.last().is_some_and(|observed| {
            matches!(
                &observed.event,
                EngineEvent::SessionState(SessionState::Idle)
            )
        })
    }

    fn deliver(&mut self, turn: TurnId, transcript: &Transcript) {
        self.deliveries.push((turn, transcript.clone()));
    }
}

struct ObservedEvent {
    event: EngineEvent,
    at: Instant,
    delivered_at: Option<Instant>,
}

impl ObservedEvent {
    fn is_terminal(&self) -> bool {
        matches!(
            &self.event,
            EngineEvent::TurnCompleted { .. }
                | EngineEvent::TurnCancelled { .. }
                | EngineEvent::TurnFailed { .. }
        )
    }

    fn label(&self) -> Option<&'static str> {
        Some(match &self.event {
            EngineEvent::TurnStarted { .. } => "started",
            EngineEvent::SessionState(SessionState::Capturing) => "capturing",
            EngineEvent::SessionState(SessionState::Transcribing) => "transcribing",
            EngineEvent::SttPartial { state, .. } => match state {
                TranscriptState::Preview => "preview",
                TranscriptState::Locked => "locked",
                TranscriptState::Final => "final-as-partial",
            },
            EngineEvent::TurnCompleted { .. } => "completed",
            EngineEvent::TurnCancelled { .. } => "cancelled",
            EngineEvent::TurnFailed { .. } => "failed",
            EngineEvent::SessionState(SessionState::Idle) | EngineEvent::AudioLevel { .. } => {
                return None;
            }
            EngineEvent::EngineError { .. }
            | EngineEvent::InputDevice(_)
            | EngineEvent::CapabilityMissing { .. }
            | EngineEvent::TurnProgress { .. }
            | EngineEvent::SessionState(SessionState::Error) => "unexpected",
        })
    }

    fn belongs_to_fixture(&self) -> bool {
        match &self.event {
            EngineEvent::TurnStarted { turn, origin } => {
                *turn == TURN && *origin == TurnOrigin::Human
            }
            EngineEvent::TurnCancelled {
                turn,
                reason,
                verdict,
            } => *turn == TURN && *reason == CancelReason::User && verdict.is_none(),
            EngineEvent::SttPartial { turn, .. }
            | EngineEvent::TurnCompleted { turn, .. }
            | EngineEvent::TurnFailed { turn, .. } => *turn == TURN,
            _ => true,
        }
    }
}

struct Observation {
    tap: EventTap,
    terminals_before_shutdown: usize,
    idle_before_shutdown: bool,
    retained: Option<Vec<f32>>,
    recognized: Option<Vec<f32>>,
    released: Instant,
    cancelled: Option<Instant>,
}

struct Timing {
    release_to_completed: Option<Duration>,
    final_to_delivery: Option<Duration>,
    cancel_to_terminal: Option<Duration>,
}

impl Observation {
    fn report(&self, label: &str, case: Case, expected: &[f32]) -> Option<Timing> {
        let trace: Vec<_> = self
            .tap
            .events
            .iter()
            .filter_map(ObservedEvent::label)
            .collect();
        let terminals: Vec<_> = self
            .tap
            .events
            .iter()
            .filter(|event| event.is_terminal())
            .collect();
        let missing = 1_usize.saturating_sub(self.terminals_before_shutdown);
        let extra = terminals.len().saturating_sub(1);
        let partials: Vec<_> = self
            .tap
            .events
            .iter()
            .filter_map(|observed| match &observed.event {
                EngineEvent::SttPartial {
                    text,
                    state,
                    language,
                    ..
                } => Some((text.as_str(), *state, language.as_deref())),
                _ => None,
            })
            .collect();
        let expected_partials = match case {
            Case::CaptureOnly => Vec::new(),
            Case::Final | Case::CancelAfterRelease => PARTIALS
                .map(|(text, state)| (text, state, Some("en")))
                .to_vec(),
        };
        let completed: Vec<_> = terminals
            .iter()
            .filter_map(|observed| match &observed.event {
                EngineEvent::TurnCompleted { transcript, .. } => Some(transcript),
                _ => None,
            })
            .collect();
        let transcript_matches = match (case, completed.as_slice()) {
            (Case::CaptureOnly, [result]) => {
                **result == Transcript::new("", TranscriptState::Final)
            }
            (Case::Final, [result]) => **result == localized(FINAL, TranscriptState::Final),
            (Case::CancelAfterRelease, []) => true,
            _ => false,
        };
        let wrong_locks = count_wrong_locks(&partials, &completed);
        let delivery_matches = match (case, self.tap.deliveries.as_slice()) {
            (Case::Final, [(turn, transcript)]) => {
                *turn == TURN && *transcript == localized(FINAL, TranscriptState::Final)
            }
            (Case::CaptureOnly | Case::CancelAfterRelease, []) => true,
            _ => false,
        };
        let ownership_matches = self
            .tap
            .events
            .iter()
            .all(ObservedEvent::belongs_to_fixture);
        let retained_matches =
            report_samples(label, "retained", self.retained.as_deref(), expected);
        let recognition_matches = case == Case::CaptureOnly
            || report_samples(label, "stt_input", self.recognized.as_deref(), expected);
        println!(
            "{label} event_order={} wrong_locks={wrong_locks} missing_terminals={missing} extra_terminals={extra} \
             final_matches={transcript_matches} injected_deliveries={} correct_ownership={ownership_matches} \
             idle_before_shutdown={}",
            trace.join(","),
            self.tap.deliveries.len(),
            self.idle_before_shutdown,
        );
        if trace != case.trace()
            || missing != 0
            || extra != 0
            || partials != expected_partials
            || wrong_locks != 0
            || !transcript_matches
            || !delivery_matches
            || !ownership_matches
            || !retained_matches
            || !recognition_matches
            || !self.idle_before_shutdown
        {
            return None;
        }
        let terminal = terminals.first()?;
        Some(Timing {
            release_to_completed: if completed.is_empty() {
                None
            } else {
                Some(terminal.at.checked_duration_since(self.released)?)
            },
            final_to_delivery: match terminal.delivered_at {
                Some(at) => Some(at.checked_duration_since(terminal.at)?),
                None => None,
            },
            cancel_to_terminal: match self.cancelled {
                Some(at) => Some(terminal.at.checked_duration_since(at)?),
                None => None,
            },
        })
    }
}

fn count_wrong_locks(
    partials: &[(&str, TranscriptState, Option<&str>)],
    completed: &[&Transcript],
) -> usize {
    let mut prefix = None;
    let mut wrong = 0;
    let results = partials
        .iter()
        .map(|(text, state, _)| (*text, *state))
        .chain(
            completed
                .iter()
                .map(|result| (result.text.as_str(), result.state)),
        );
    for (text, state) in results {
        let breaks_prefix = prefix.is_some_and(|locked| {
            text != locked
                && !text
                    .strip_prefix(locked)
                    .is_some_and(|suffix| suffix.starts_with(' '))
        });
        if breaks_prefix
            || (state == TranscriptState::Locked && (text != LOCKED || prefix.is_some()))
        {
            wrong += 1;
        }
        if state == TranscriptState::Locked {
            prefix = Some(text);
        }
    }
    wrong
}

fn report_samples(label: &str, source: &str, actual: Option<&[f32]>, expected: &[f32]) -> bool {
    let samples = actual.unwrap_or_default();
    let clipped = samples
        .iter()
        .find(|sample| **sample != 0.0)
        .and_then(|first| expected.iter().position(|sample| sample == first))
        .map_or_else(|| "unavailable".to_owned(), |count| count.to_string());
    let mismatched = expected
        .iter()
        .zip(samples)
        .filter(|(left, right)| left != right)
        .count();
    let missing = expected.len().saturating_sub(samples.len());
    let extra = samples.len().saturating_sub(expected.len());
    println!(
        "{label} sample_source={source} observed={} missing={missing} extra={extra} \
         position_mismatches={mismatched} clipped_onset_samples={clipped}",
        samples.len(),
    );
    actual.is_some() && mismatched == 0 && missing == 0 && extra == 0
}

fn distribution(metric: &str, timings: &[Timing], select: impl Fn(&Timing) -> Option<Duration>) {
    let mut values: Vec<_> = timings
        .iter()
        .filter_map(select)
        .map(|time| time.as_nanos())
        .collect();
    values.sort_unstable();
    if let (Some(first), Some(last)) = (values.first(), values.last()) {
        let count = values.len();
        let lower = values[(count - 1) / 2];
        let upper = values[count / 2];
        let median = lower + (upper - lower) / 2;
        println!("{metric} n={count} min={first} median={median} max={last}");
    } else {
        println!("{metric}=unavailable n=0");
    }
}

#[cfg(target_os = "linux")]
fn peak_rss_bytes() -> Option<u64> {
    let status = std::fs::read_to_string("/proc/self/status").ok()?;
    let peak = status
        .lines()
        .find_map(|line| line.strip_prefix("VmHWM:"))?;
    let mut fields = peak.split_whitespace();
    let kib = fields.next()?.parse::<u64>().ok()?;
    (fields.next()? == "kB" && kib > 0).then_some(())?;
    kib.checked_mul(1024)
}

#[cfg(not(target_os = "linux"))]
fn peak_rss_bytes() -> Option<u64> {
    None
}

fn require(condition: bool, failure: &'static str) -> Outcome<()> {
    if condition {
        Ok(())
    } else {
        Err(failure.into())
    }
}
