#![forbid(unsafe_code)]

use std::f64::consts::TAU;
use std::num::NonZeroUsize;

use viky_pcm::{FormatError, MAX_INPUT_HZ, Mono16k};

fn channels(count: usize) -> NonZeroUsize {
    NonZeroUsize::new(count).expect("a channel count")
}

fn tone(rate: u32, frequency: f64, frames: usize) -> Vec<f32> {
    (0..frames)
        .map(|frame| (0.5 * (TAU * frequency * frame as f64 / f64::from(rate)).sin()) as f32)
        .collect()
}

fn convert(rate: u32, count: usize, audio: &[f32], pieces: &[usize]) -> Vec<f32> {
    let mut converter = Mono16k::new(rate, channels(count)).expect("a supported rate");
    let mut output = Vec::new();
    let mut rest = audio;
    for frames in pieces.iter().cycle() {
        let (now, later) = rest.split_at((frames * count).min(rest.len()));
        converter
            .push(now, &mut output)
            .expect("finite whole frames");
        rest = later;
        if rest.is_empty() {
            break;
        }
    }
    converter.finish(&mut output).expect("a converted tail");
    output
}

fn level(audio: &[f32]) -> f64 {
    let energy: f64 = audio.iter().map(|sample| f64::from(*sample).powi(2)).sum();
    (energy / audio.len() as f64).sqrt()
}

#[test]
fn every_rate_gives_the_exact_length() {
    let common = [8_000, 11_025, 16_000, 22_050, 44_100, 48_000, 96_000];
    let lengths = [0, 1, 2, 441, 639, 640, 641, 4_800, 44_100];
    let odd = [(7, 15), (44_101, 2), (44_101, 45_000)];
    for (rate, frames) in common
        .into_iter()
        .flat_map(|rate| lengths.map(|frames| (rate, frames)))
        .chain(odd)
    {
        let expected = (frames as u64 * 16_000 + u64::from(rate) / 2) / u64::from(rate);
        let output = convert(rate, 1, &tone(rate, 1.0, frames), &[1_000]);
        assert_eq!(output.len() as u64, expected, "rate={rate} frames={frames}");
    }
}

#[test]
fn callback_sizes_do_not_change_the_result() {
    let audio = tone(44_100, 440.0, 30_000);
    let whole = convert(44_100, 1, &audio, &[30_000]);
    assert_eq!(convert(44_100, 1, &audio, &[1, 511, 2_048, 7]), whole);
}

#[test]
fn a_tone_keeps_its_place_and_level() {
    for rate in [8_000, 44_100, 48_000] {
        let output = convert(rate, 1, &tone(rate, 440.0, rate as usize), &[480]);
        let expected = tone(16_000, 440.0, 16_000);
        for (index, (got, want)) in output
            .iter()
            .zip(&expected)
            .enumerate()
            .skip(800)
            .take(14_400)
        {
            assert!(
                (got - want).abs() < 0.01,
                "rate={rate} sample={index}: {got} is not {want}"
            );
        }
    }
}

#[test]
fn sound_above_the_output_range_does_not_fold_into_speech() {
    let output = convert(48_000, 1, &tone(48_000, 11_000.0, 48_000), &[480]);
    assert!(
        level(&output[800..15_200]) < 0.001,
        "{}",
        level(&output[800..15_200])
    );
}

#[test]
fn channels_are_averaged_and_overshoot_is_limited() {
    assert_eq!(
        convert(16_000, 2, &[0.5, -0.5, 1.0, 0.5, 3.0, 3.0], &[2]),
        [0.0, 0.75, 1.0]
    );
    let loud: Vec<f32> = tone(48_000, 300.0, 9_600)
        .iter()
        .map(|sample| sample * 4.0)
        .collect();
    assert!(
        convert(48_000, 1, &loud, &[480])
            .iter()
            .all(|sample| sample.abs() <= 1.0)
    );
}

#[test]
fn refused_audio_is_named_and_changes_nothing() {
    let mut converter = Mono16k::new(48_000, channels(2)).expect("a supported rate");
    let mut output = Vec::new();
    assert_eq!(
        converter.push(&[0.0; 3], &mut output),
        Err(FormatError::PartialFrame {
            samples: 3,
            channels: 2
        })
    );
    assert_eq!(
        converter.push(&[0.0, 0.0, f32::NAN, 0.0], &mut output),
        Err(FormatError::NotFinite { position: 2 })
    );
    converter.finish(&mut output).expect("an empty tail");
    assert!(output.is_empty());
}

#[test]
fn rates_outside_the_range_are_refused() {
    for hz in [0, MAX_INPUT_HZ + 1, u32::MAX] {
        assert_eq!(
            Mono16k::new(hz, channels(1)).err(),
            Some(FormatError::UnsupportedRate { hz })
        );
    }
    assert!(Mono16k::new(MAX_INPUT_HZ, channels(1)).is_ok());
}
