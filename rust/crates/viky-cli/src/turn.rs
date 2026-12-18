use std::error::Error;
use std::fs::{self, File};
use std::io::Write;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};
use std::{env, process};

use viky_core::{EngineEvent, InputKind, SessionPolicy, SessionState, TurnId, TurnOrigin};

use crate::host::CaptureHost;

const SAMPLE_COUNT: usize = 16_000;
const CHUNK_SIZE: usize = 1_600;

type Outcome<T> = Result<T, Box<dyn Error>>;

pub(crate) fn run() -> Outcome<()> {
    let pcm: Vec<f32> = (0..SAMPLE_COUNT)
        .map(|index| if index % 2 == 0 { 0.5 } else { -0.5 })
        .collect();
    retained_take_is_readable_until_the_next_turn(&pcm)?;
    retention_off_returns_no_audio(&pcm)
}

fn retained_take_is_readable_until_the_next_turn(pcm: &[f32]) -> Outcome<()> {
    let mut host = CaptureHost::new(SessionPolicy {
        retain_take_audio: true,
        ..SessionPolicy::default()
    })?;
    record(&mut host, pcm)?;
    expect_trace(
        "retained",
        &host.drain_events(),
        &[
            "turn.started(1)",
            "capturing",
            "turn.completed(1,empty)",
            "idle",
        ],
    )?;

    let turn = TurnId(1);
    let first = host
        .take_audio(turn)
        .ok_or("the retained take is missing")?;
    let second = host
        .take_audio(turn)
        .ok_or("the second read found no take")?;
    ensure(first == pcm && second == pcm, "a read changed the samples")?;
    println!("samples={} reads=2", first.len());
    save_once(first)?;

    start(&mut host)?;
    ensure(
        host.take_audio(turn).is_none(),
        "the next turn left the replaced take readable",
    )?;
    host.send(InputKind::Shutdown)?;
    ensure(host.is_released(), "shutdown left capture or a timer open")?;
    expect_trace(
        "shutdown",
        &host.drain_events(),
        &["turn.started(2)", "capturing", "turn.cancelled(2)", "idle"],
    )
}

fn retention_off_returns_no_audio(pcm: &[f32]) -> Outcome<()> {
    let mut host = CaptureHost::new(SessionPolicy::default())?;
    record(&mut host, pcm)?;
    ensure(
        host.take_audio(TurnId(1)).is_none(),
        "audio was retained without permission",
    )?;
    host.send(InputKind::Shutdown)?;
    expect_trace(
        "unretained",
        &host.drain_events(),
        &[
            "turn.started(1)",
            "capturing",
            "turn.completed(1,empty)",
            "idle",
        ],
    )?;
    ensure(host.is_released(), "shutdown left capture or a timer open")
}

fn record(host: &mut CaptureHost, pcm: &[f32]) -> Outcome<()> {
    start(host)?;
    for chunk in pcm.chunks(CHUNK_SIZE) {
        host.capture(chunk)?;
    }
    host.send(InputKind::StopTurn)?;
    Ok(())
}

fn start(host: &mut CaptureHost) -> Outcome<()> {
    host.send(InputKind::StartTurn {
        origin: TurnOrigin::Human,
        transcribe: false,
    })?;
    Ok(())
}

fn save_once(samples: &[f32]) -> Outcome<()> {
    let bytes: Vec<u8> = samples
        .iter()
        .flat_map(|sample| sample.to_le_bytes())
        .collect();
    let directory = TemporaryDirectory::create()?;
    let path = directory.path.join("take.f32le");
    File::create_new(&path)?.write_all(&bytes)?;
    ensure(
        fs::read(&path)? == bytes,
        "the saved take differs from the capture",
    )?;
    println!("saved=1 bytes={}", bytes.len());
    Ok(())
}

struct TemporaryDirectory {
    path: PathBuf,
}

impl TemporaryDirectory {
    fn create() -> Outcome<Self> {
        let nanoseconds = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
        let name = format!("viky-cli-{}-{nanoseconds}", process::id());
        let path = env::temp_dir().join(name);
        fs::create_dir(&path)?;
        Ok(Self { path })
    }
}

impl Drop for TemporaryDirectory {
    fn drop(&mut self) {
        if let Err(error) = fs::remove_dir_all(&self.path) {
            eprintln!("could not remove {}: {error}", self.path.display());
        }
    }
}

fn expect_trace(label: &str, events: &[EngineEvent], expected: &[&str]) -> Outcome<()> {
    let actual: Vec<String> = events.iter().filter_map(describe).collect();
    println!("trace[{label}]={}", actual.join(" "));
    if actual == expected {
        Ok(())
    } else {
        Err(format!("{label}: expected {expected:?}, got {actual:?}").into())
    }
}

fn describe(event: &EngineEvent) -> Option<String> {
    match event {
        EngineEvent::AudioLevel { .. } => None,
        EngineEvent::SessionState(state) => Some(
            match state {
                SessionState::Idle => "idle",
                SessionState::Capturing => "capturing",
                SessionState::Transcribing => "transcribing",
                SessionState::Error => "error",
            }
            .to_owned(),
        ),
        EngineEvent::TurnStarted { turn, .. } => Some(format!("turn.started({})", turn.0)),
        EngineEvent::TurnCompleted {
            turn, transcript, ..
        } => {
            let contents = if transcript.text.is_empty() {
                "empty"
            } else {
                "text"
            };
            Some(format!("turn.completed({},{contents})", turn.0))
        }
        EngineEvent::TurnFailed { turn, failure, .. } => {
            Some(format!("turn.failed({},{})", turn.0, failure.code))
        }
        EngineEvent::TurnCancelled { turn, .. } => Some(format!("turn.cancelled({})", turn.0)),
        EngineEvent::TurnProgress { turn, .. } => Some(format!("turn.progress({})", turn.0)),
        EngineEvent::SttPartial { turn, .. } => Some(format!("stt.partial({})", turn.0)),
        EngineEvent::InputDevice(_) => Some("input.device".to_owned()),
        EngineEvent::CapabilityMissing { command, .. } => {
            Some(format!("capability.missing({command})"))
        }
        EngineEvent::EngineError { failure } => Some(format!("engine.error({})", failure.code)),
    }
}

fn ensure(condition: bool, failure: &'static str) -> Outcome<()> {
    if condition {
        Ok(())
    } else {
        Err(failure.into())
    }
}
