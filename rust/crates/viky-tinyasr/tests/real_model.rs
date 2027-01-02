#![forbid(unsafe_code)]

use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use viky_stt::{
    Failure, Hints, HintsSnapshot, LiveSttEngine, LiveTake, LiveWorker, Pcm, PushRefusal,
    SttEngine, Transcript, TranscriptState,
};
use viky_tinyasr::{Directory, TinyAsr, pack};

const RATE_HZ: u32 = 16_000;
const BUFFER: usize = 1_600;

fn required(name: &str) -> PathBuf {
    PathBuf::from(std::env::var_os(name).unwrap_or_else(|| panic!("set {name}")))
}

fn engine() -> TinyAsr<Directory> {
    let pack = pack("en-ru-uk").expect("the catalogue lists English");
    let directory = Directory::new(pack, required("VIKY_TINYASR_MODEL_DIR"));
    TinyAsr::new(directory, &[pack]).expect("one pack is enough")
}

fn recording() -> Vec<f32> {
    let bytes = std::fs::read(required("VIKY_TINYASR_AUDIO")).expect("the recording opens");
    let field = |at: usize| u32::from_le_bytes(bytes[at..at + 4].try_into().expect("four bytes"));
    let (mut at, mut format) = (12, None);
    loop {
        let (body, size) = (at + 8, field(at + 4) as usize);
        match &bytes[at..at + 4] {
            b"fmt " => format = Some((field(body), field(body + 4), bytes[body + 14])),
            b"data" => {
                let data = &bytes[body..body + size];
                let (kind, rate, bits) = format.expect("fmt comes before data");
                assert_eq!((kind >> 16, rate), (1, RATE_HZ), "use 16 kHz mono audio");
                return match bits {
                    16 => data
                        .as_chunks::<2>()
                        .0
                        .iter()
                        .map(|sample| f32::from(i16::from_le_bytes(*sample)) / 32_768.0)
                        .collect(),
                    32 => data
                        .as_chunks::<4>()
                        .0
                        .iter()
                        .map(|sample| f32::from_le_bytes(*sample))
                        .collect(),
                    _ => panic!("use 16-bit integer or 32-bit float WAV, not {bits} bits"),
                };
            }
            _ => {}
        }
        at = body + size + size % 2;
    }
}

fn hints(language: Option<&str>) -> HintsSnapshot {
    HintsSnapshot::freeze(&Hints {
        language: language.map(str::to_owned),
        ..Hints::default()
    })
}

fn assert_recognized(result: &Transcript) {
    assert_eq!(result.state, TranscriptState::Final);
    assert_eq!(result.language.as_deref(), Some("en"));
    let text = result.text.to_lowercase();
    for word in ["fox", "dog", "cloud"] {
        assert_eq!(text.matches(word).count(), 1, "{word} in {text}");
    }
    let words = result.words.as_ref().expect("words have times");
    assert!(
        words
            .windows(2)
            .all(|pair| pair[0].start_seconds <= pair[1].start_seconds)
    );
    assert!(
        words
            .iter()
            .all(|word| word.start_seconds >= 0.0 && word.end_seconds >= word.start_seconds)
    );
}

struct Playback<'a> {
    pcm: &'a [f32],
    consumed: usize,
    first_text_after: Option<usize>,
    previews: usize,
    slowest_step: Duration,
    step_started: Option<Instant>,
}

impl LiveTake for Playback<'_> {
    fn next(&mut self) -> Result<Option<Pcm<'_>>, Failure> {
        if let Some(started) = self.step_started.replace(Instant::now()) {
            self.slowest_step = self.slowest_step.max(started.elapsed());
        }
        let rest = &self.pcm[self.consumed..];
        let mono = &rest[..rest.len().min(BUFFER)];
        self.consumed += mono.len();
        Ok((!mono.is_empty()).then_some(Pcm {
            mono,
            rate_hz: RATE_HZ,
        }))
    }

    fn update(&mut self, visible: Transcript) -> Result<(), Failure> {
        assert_eq!(visible.state, TranscriptState::Preview);
        self.previews += 1;
        if !visible.text.is_empty() {
            self.first_text_after.get_or_insert(self.consumed);
        }
        Ok(())
    }
}

#[test]
#[ignore = "needs VIKY_TINYASR_MODEL_DIR and VIKY_TINYASR_AUDIO"]
fn finished_and_live_takes_agree_on_the_recording() {
    let engine = engine();
    let pcm = recording();
    for language in [None, Some("en")] {
        let started = Instant::now();
        let audio = Pcm {
            mono: &pcm,
            rate_hz: RATE_HZ,
        };
        assert_recognized(
            &engine
                .transcribe(audio, hints(language), &|| false)
                .unwrap(),
        );
        println!("{language:?} finished take: {:?}", started.elapsed());

        let mut take = Playback {
            pcm: &pcm,
            consumed: 0,
            first_text_after: None,
            previews: 0,
            slowest_step: Duration::ZERO,
            step_started: None,
        };
        let started = Instant::now();
        let result = engine.live(&mut take, hints(language), &|| false).unwrap();
        println!(
            "{language:?} live take: {:?}, {} previews, first text after {:.2} s of audio, slowest step {:?}",
            started.elapsed(),
            take.previews,
            take.first_text_after.unwrap() as f64 / f64::from(RATE_HZ),
            take.slowest_step
        );
        assert_recognized(&result);
        assert!(take.previews > 3 && take.first_text_after.unwrap() < pcm.len() / 2);
    }
}

#[test]
#[ignore = "needs VIKY_TINYASR_MODEL_DIR and VIKY_TINYASR_AUDIO"]
fn leading_silence_shifts_word_times_without_losing_the_opening() {
    let engine = engine();
    let speech = recording();
    let lead = 47;
    let mut pcm = vec![0.0; lead * RATE_HZ as usize];
    pcm.extend(&speech);
    let worker = LiveWorker::spawn(
        Arc::new(engine),
        hints(None),
        NonZeroUsize::new(RATE_HZ as usize).unwrap(),
    )
    .unwrap();
    for buffer in pcm.chunks(BUFFER) {
        let mut samples = buffer.to_vec();
        while let Err(rejected) = worker.try_push(samples) {
            assert!(matches!(rejected.refusal, PushRefusal::Full { .. }));
            samples = rejected.samples;
            std::thread::yield_now();
        }
    }
    let result = worker.finish().unwrap();
    assert_recognized(&result);
    let first = result.words.unwrap()[0].start_seconds;
    assert!(
        (lead as f64 - 0.5..lead as f64 + 1.0).contains(&first),
        "{first}"
    );
}
