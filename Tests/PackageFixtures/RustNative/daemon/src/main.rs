#![forbid(unsafe_code)]

use std::error::Error;
use std::num::NonZeroUsize;
use std::path::Path;
use std::sync::Arc;

use viky_stt::{
    Failure, Hints, HintsSnapshot, LiveSttEngine, LiveTake, LiveWorker, Pcm, SttEngine, Transcript,
    TranscriptState, code,
};
use viky_tinyasr::{Directory, TinyAsr, pack};

const RATE_HZ: u32 = 16_000;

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

fn main() -> Result<(), Box<dyn Error>> {
    missing_model_fails_by_name()?;
    a_live_take_stops_and_cancels()?;
    println!("daemon fixture: ok");
    Ok(())
}
