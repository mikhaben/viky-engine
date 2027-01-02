#![forbid(unsafe_code)]

use std::env;
use std::error::Error;
use std::fs::{self, File};
use std::io::{self, Write};
use std::num::NonZeroUsize;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use viky_stt::{
    Failure, Hints, HintsSnapshot, LiveSttEngine, LiveTake, LiveWorker, Pcm, PushRefusal,
    SttEngine, Transcript, TranscriptState, code,
};
use viky_tinyasr::install::{Fetch, InstallError, PackStore, Status};
use viky_tinyasr::{Directory, TinyAsr, pack};

const RATE_HZ: u32 = 16_000;
const PREVIEW_DEADLINE: Duration = Duration::from_secs(120);

struct Counting;

impl LiveSttEngine for Counting {
    fn live(
        &self,
        take: &mut dyn LiveTake,
        _hints: HintsSnapshot,
        _cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure> {
        let mut samples = 0;
        while let Some(pcm) = take.next()? {
            samples += pcm.mono.len();
            take.update(heard(samples, TranscriptState::Preview))?;
        }
        Ok(heard(samples, TranscriptState::Final))
    }
}

fn heard(samples: usize, state: TranscriptState) -> Transcript {
    Transcript {
        text: format!("{samples} samples"),
        state,
        language: None,
        confidence: None,
        words: None,
        segments: None,
    }
}

fn hints() -> HintsSnapshot {
    HintsSnapshot::freeze(&Hints {
        language: Some("en".to_owned()),
        ..Hints::default()
    })
}

fn worker<Engine>(engine: Engine) -> Result<LiveWorker, Failure>
where
    Engine: LiveSttEngine + Send + Sync + 'static,
{
    let capacity = NonZeroUsize::new(RATE_HZ as usize).unwrap_or(NonZeroUsize::MIN);
    LiveWorker::spawn(Arc::new(engine), hints(), capacity)
}

fn expect_failure<Value>(result: Result<Value, Failure>, code: &str) -> Result<(), String> {
    match result {
        Err(failure) if failure.code == code => Ok(()),
        Err(failure) => Err(format!("expected {code}, got {}: {failure}", failure.code)),
        Ok(_) => Err(format!("expected {code}, got a result")),
    }
}

fn missing_model_fails_by_name() -> Result<(), Box<dyn Error>> {
    let pack = pack("en-ru-uk").ok_or("the catalogue lost en-ru-uk")?;
    let engine = TinyAsr::new(
        Directory::new(pack, Path::new("/nonexistent/tinyasr")),
        &[pack],
    )?;
    let silence = vec![0.0; RATE_HZ as usize];
    let pcm = Pcm {
        mono: &silence,
        rate_hz: RATE_HZ,
    };
    expect_failure(
        engine.transcribe(pcm, hints(), &|| false),
        "stt-model-missing",
    )?;
    let live = worker(engine)?;
    expect_failure(live.finish(), "stt-model-missing")?;
    Ok(())
}

fn a_live_take_stops_and_cancels() -> Result<(), Box<dyn Error>> {
    let take = worker(Counting)?;
    for _ in 0..10 {
        take.try_push(vec![0.0; 1_600])?;
    }
    let result = take.finish()?;
    if result.text != "16000 samples" {
        return Err(format!("the take lost audio: {}", result.text).into());
    }

    let take = worker(Counting)?;
    take.try_push(vec![0.0; 1_600])?;
    take.cancel_token().cancel();
    expect_failure(take.finish(), code::CANCELLED)?;
    Ok(())
}

struct LocalFolder(PathBuf);

impl Fetch for LocalFolder {
    fn get(
        &mut self,
        url: &str,
        _expected_bytes: u64,
        into: &mut dyn Write,
        _cancelled: &dyn Fn() -> bool,
    ) -> Result<(), InstallError> {
        let file = url.rsplit('/').next().unwrap_or(url);
        let mut source = File::open(self.0.join(file)).map_err(InstallError::transport)?;
        io::copy(&mut source, into).map_err(InstallError::transport)?;
        Ok(())
    }
}

struct Scratch(PathBuf);

impl Scratch {
    fn new() -> io::Result<Self> {
        let path = env::temp_dir().join(format!("viky-daemon-fixture-{}", std::process::id()));
        fs::create_dir(&path)?;
        Ok(Self(path))
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn expect_status(store: &PackStore, expected: Status) -> Result<(), Box<dyn Error>> {
    let status = store.status("en-ru-uk")?;
    if status != expected {
        return Err(format!("expected the pack to be {expected:?}, found {status:?}").into());
    }
    Ok(())
}

fn a_failed_install_leaves_no_pack() -> Result<(), Box<dyn Error>> {
    let scratch = Scratch::new()?;
    let store = PackStore::open(&scratch.0)?;
    expect_status(&store, Status::Absent)?;
    let mut offline = LocalFolder(PathBuf::from("/nonexistent"));
    match store.install("en-ru-uk", &mut offline, &mut |_, _| {}, &|| false) {
        Err(InstallError::Transport(_)) => {}
        outcome => return Err(format!("expected a transport failure, got {outcome:?}").into()),
    }
    match store.install("en-ru-uk", &mut offline, &mut |_, _| {}, &|| true) {
        Err(InstallError::Cancelled) => {}
        outcome => return Err(format!("expected a cancelled install, got {outcome:?}").into()),
    }
    expect_status(&store, Status::Absent)
}

fn a_real_pack_installs_transcribes_and_leaves(
    published: &Path,
    recording: &Path,
) -> Result<(), Box<dyn Error>> {
    let scratch = Scratch::new()?;
    let store = PackStore::open(&scratch.0)?;
    let mut source = LocalFolder(published.to_owned());
    store.install("en-ru-uk", &mut source, &mut |_, _| {}, &|| false)?;
    expect_status(&store, Status::Verified)?;

    let pack = pack("en-ru-uk").ok_or("the catalogue lost en-ru-uk")?;
    let take = worker(TinyAsr::new(store.clone(), &[pack])?)?;
    let mut previews = 0;
    for buffer in float_samples(recording)?.chunks(1_600) {
        let mut samples = buffer.to_vec();
        while let Err(rejected) = take.try_push(samples) {
            if !matches!(rejected.refusal, PushRefusal::Full { .. }) {
                return Err(take.finish().err().map_or(rejected.into(), Into::into));
            }
            samples = rejected.samples;
            std::thread::yield_now();
        }
        previews += usize::from(take.take_preview().is_some());
    }
    let asked = Instant::now();
    while previews == 0 && asked.elapsed() < PREVIEW_DEADLINE {
        std::thread::sleep(Duration::from_millis(10));
        previews += usize::from(take.take_preview().is_some());
    }
    let result = take.finish()?;
    if previews == 0 || result.words.is_none() || result.state != TranscriptState::Final {
        return Err(format!("{previews} previews, then {result:?}").into());
    }
    println!("{previews} previews, then: {}", result.text);

    store.remove("en-ru-uk")?;
    expect_status(&store, Status::Absent)
}

fn float_samples(recording: &Path) -> Result<Vec<f32>, Box<dyn Error>> {
    let bytes = fs::read(recording)?;
    let data = bytes
        .windows(4)
        .position(|name| name == b"data")
        .ok_or("the recording has no data chunk")?;
    Ok(bytes[data + 8..]
        .as_chunks::<4>()
        .0
        .iter()
        .map(|sample| f32::from_le_bytes(*sample))
        .collect())
}

fn main() -> Result<(), Box<dyn Error>> {
    missing_model_fails_by_name()?;
    a_live_take_stops_and_cancels()?;
    a_failed_install_leaves_no_pack()?;
    match (
        env::var_os("VIKY_TINYASR_MODEL_DIR"),
        env::var_os("VIKY_TINYASR_AUDIO"),
    ) {
        (Some(published), Some(recording)) => {
            a_real_pack_installs_transcribes_and_leaves(published.as_ref(), recording.as_ref())?;
        }
        _ => {
            println!("real pack: skipped, VIKY_TINYASR_MODEL_DIR and VIKY_TINYASR_AUDIO are unset")
        }
    }
    println!("daemon fixture: ok");
    Ok(())
}
