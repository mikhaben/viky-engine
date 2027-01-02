#![forbid(unsafe_code)]

mod error;

use std::num::NonZeroUsize;

use rubato::{FftFixedIn, Resampler};

pub use error::FormatError;

pub const OUTPUT_HZ: u32 = 16_000;
pub const MAX_INPUT_HZ: u32 = 768_000;
const BLOCKS_PER_SECOND: u32 = 25;

pub struct Mono16k {
    input_hz: u32,
    channels: NonZeroUsize,
    received: u64,
    emitted: u64,
    resampling: Option<Resampling>,
}

struct Resampling {
    filter: FftFixedIn<f32>,
    block: usize,
    waiting: Vec<f32>,
    converted: Vec<f32>,
    delay: usize,
}

impl Mono16k {
    pub fn new(input_hz: u32, channels: NonZeroUsize) -> Result<Self, FormatError> {
        if !(1..=MAX_INPUT_HZ).contains(&input_hz) {
            return Err(FormatError::UnsupportedRate { hz: input_hz });
        }
        let resampling = (input_hz != OUTPUT_HZ)
            .then(|| Resampling::new(input_hz))
            .transpose()?;
        Ok(Self {
            input_hz,
            channels,
            received: 0,
            emitted: 0,
            resampling,
        })
    }

    pub fn push(&mut self, interleaved: &[f32], output: &mut Vec<f32>) -> Result<(), FormatError> {
        let channels = self.channels.get();
        if !interleaved.len().is_multiple_of(channels) {
            return Err(FormatError::PartialFrame {
                samples: interleaved.len(),
                channels,
            });
        }
        if let Some(position) = interleaved.iter().position(|sample| !sample.is_finite()) {
            return Err(FormatError::NotFinite { position });
        }
        let mono = interleaved.chunks_exact(channels).map(|frame| {
            let sum: f64 = frame.iter().copied().map(f64::from).sum();
            (sum / channels as f64) as f32
        });
        let before = output.len();
        match &mut self.resampling {
            None => output.extend(mono.map(|sample| sample.clamp(-1.0, 1.0))),
            Some(resampling) => {
                resampling.waiting.extend(mono);
                resampling.convert_full_blocks(output)?;
            }
        }
        self.received += (interleaved.len() / channels) as u64;
        self.emitted += (output.len() - before) as u64;
        Ok(())
    }

    pub fn finish(mut self, output: &mut Vec<f32>) -> Result<(), FormatError> {
        let Some(resampling) = &mut self.resampling else {
            return Ok(());
        };
        let rate = u64::from(self.input_hz);
        let expected = (self.received * u64::from(OUTPUT_HZ) + rate / 2) / rate;
        let end = output.len() + (expected - self.emitted) as usize;
        while output.len() < end {
            resampling.waiting.resize(resampling.block, 0.0);
            resampling.convert_full_blocks(output)?;
        }
        output.truncate(end);
        Ok(())
    }
}

impl Resampling {
    fn new(input_hz: u32) -> Result<Self, FormatError> {
        let block = input_hz.div_ceil(BLOCKS_PER_SECOND) as usize;
        let filter = FftFixedIn::new(input_hz as usize, OUTPUT_HZ as usize, block, 1, 1)
            .map_err(FormatError::resampler)?;
        Ok(Self {
            block,
            waiting: Vec::with_capacity(block),
            converted: vec![0.0; filter.output_frames_max()],
            delay: filter.output_delay(),
            filter,
        })
    }

    fn convert_full_blocks(&mut self, output: &mut Vec<f32>) -> Result<(), FormatError> {
        let mut used = 0;
        while let Some(block) = self.waiting.get(used..used + self.block) {
            let (read, written) = self
                .filter
                .process_into_buffer(&[block], &mut [&mut self.converted[..]], None)
                .map_err(FormatError::resampler)?;
            used += read;
            let skipped = self.delay.min(written);
            self.delay -= skipped;
            output.extend(
                self.converted[skipped..written]
                    .iter()
                    .map(|sample| sample.clamp(-1.0, 1.0)),
            );
        }
        self.waiting.drain(..used);
        Ok(())
    }
}
