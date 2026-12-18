use std::env;
use std::error::Error;
use std::path::Path;

use viky_local::{Fixture, RUNTIME_VERSION, Recognizer, Runtime, Synthesizer, spoken_words};

type Outcome = Result<(), Box<dyn Error>>;

const TRAILING_SILENCE_SAMPLES: usize = 16_000;
const SPEAKER: u32 = 0;

pub(crate) fn run(fixture_directory: &Path) -> Outcome {
    env::set_current_dir(fixture_directory)
        .map_err(|error| format!("the fixture directory could not be entered: {error}"))?;
    let fixture = Fixture::open(Path::new(""))?;
    for file in &fixture.verified {
        println!("asset={} sha256={}", file.path.display(), file.sha256);
    }
    let runtime = Runtime::load(&fixture.runtime_library)?;
    println!(
        "runtime=sherpa-onnx version={RUNTIME_VERSION} library={}",
        fixture.runtime_library.display()
    );
    recognize(&runtime, &fixture)?;
    synthesize(&runtime, &fixture)
}

fn recognize(runtime: &Runtime, fixture: &Fixture) -> Outcome {
    let mut recognizer = Recognizer::load(runtime, &fixture.recognizer)?;
    let transcription = recognizer.transcribe(
        &fixture.recording.samples,
        fixture.recording.sample_rate,
        TRAILING_SILENCE_SAMPLES,
    )?;
    let expected = &fixture.expected;
    let heard = spoken_words(&transcription.text);
    let matching = heard
        .iter()
        .zip(&expected.spoken_words)
        .take_while(|(heard, expected)| heard == expected)
        .count();
    println!(
        "recognized_words={} expected_words={} matching_leading_words={matching} \
         language_reported={}",
        heard.len(),
        expected.spoken_words.len(),
        transcription.language.is_some()
    );
    if heard != expected.spoken_words {
        return Err("the recognized words differ from the expected words".into());
    }
    if transcription
        .language
        .is_some_and(|language| language != expected.language)
    {
        return Err("the recognized language differs from the expected language".into());
    }
    Ok(())
}

fn synthesize(runtime: &Runtime, fixture: &Fixture) -> Outcome {
    let mut synthesizer = Synthesizer::load(runtime, &fixture.synthesizer)?;
    let expected = &fixture.expected;
    let speech = synthesizer.synthesize(&expected.reference_text, SPEAKER)?;
    let peak = speech
        .samples
        .iter()
        .fold(0.0_f32, |peak, sample| peak.max(sample.abs()));
    println!(
        "speech_samples={} speech_sample_rate={} peak={peak}",
        speech.samples.len(),
        speech.sample_rate
    );
    if speech.sample_rate != expected.speech_sample_rate.get() {
        return Err(format!(
            "speech sample rate: expected {}, got {}",
            expected.speech_sample_rate, speech.sample_rate
        )
        .into());
    }
    if peak == 0.0 {
        return Err("the synthesized speech is silent".into());
    }
    Ok(())
}
