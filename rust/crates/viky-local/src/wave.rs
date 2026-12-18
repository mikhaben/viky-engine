use std::error::Error;
use std::fmt;

use crate::audio::MonoAudio;

const INTEGER_PCM: u16 = 1;
const FORMAT_CHUNK_BYTES: usize = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum WaveFailure {
    NotWave,
    Truncated,
    MissingFormat,
    MissingSamples,
    UnsupportedFormat {
        encoding: u16,
        channels: u16,
        bits: u16,
    },
}

impl fmt::Display for WaveFailure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotWave => formatter.write_str("it is not a RIFF WAVE file"),
            Self::Truncated => formatter.write_str("a chunk ends before its declared size"),
            Self::MissingFormat => formatter.write_str("it declares no format before its samples"),
            Self::MissingSamples => formatter.write_str("it contains no samples"),
            Self::UnsupportedFormat {
                encoding,
                channels,
                bits,
            } => write!(
                formatter,
                "it has encoding {encoding}, {channels} channel(s) and {bits} bits; required \
                 encoding {INTEGER_PCM}, 1 channel and 16 bits"
            ),
        }
    }
}

impl Error for WaveFailure {}

pub(crate) fn parse(bytes: &[u8]) -> Result<MonoAudio, WaveFailure> {
    let mut remaining = bytes
        .strip_prefix(b"RIFF")
        .and_then(|rest| rest.get(4..))
        .and_then(|rest| rest.strip_prefix(b"WAVE"))
        .ok_or(WaveFailure::NotWave)?;
    let mut format = None;
    while let Some((&[a, b, c, d, size @ ..], rest)) = remaining.split_first_chunk::<8>() {
        let size = u32::from_le_bytes(size) as usize;
        let body = rest.get(..size).ok_or(WaveFailure::Truncated)?;
        match &[a, b, c, d] {
            b"fmt " => format = Some(mono_sample_rate(body)?),
            b"data" => {
                let sample_rate = format.ok_or(WaveFailure::MissingFormat)?;
                return Ok(MonoAudio {
                    samples: samples(body)?,
                    sample_rate,
                });
            }
            _ => {}
        }
        remaining = rest.get(size + size % 2..).unwrap_or_default();
    }
    Err(WaveFailure::MissingSamples)
}

fn mono_sample_rate(body: &[u8]) -> Result<u32, WaveFailure> {
    let &[e0, e1, c0, c1, r0, r1, r2, r3, _, _, _, _, _, _, b0, b1] = body
        .first_chunk::<FORMAT_CHUNK_BYTES>()
        .ok_or(WaveFailure::Truncated)?;
    let encoding = u16::from_le_bytes([e0, e1]);
    let channels = u16::from_le_bytes([c0, c1]);
    let bits = u16::from_le_bytes([b0, b1]);
    if (encoding, channels, bits) != (INTEGER_PCM, 1, 16) {
        return Err(WaveFailure::UnsupportedFormat {
            encoding,
            channels,
            bits,
        });
    }
    Ok(u32::from_le_bytes([r0, r1, r2, r3]))
}

fn samples(body: &[u8]) -> Result<Vec<f32>, WaveFailure> {
    let (frames, remainder) = body.as_chunks::<2>();
    if !remainder.is_empty() {
        return Err(WaveFailure::Truncated);
    }
    if body.is_empty() {
        return Err(WaveFailure::MissingSamples);
    }
    Ok(frames
        .iter()
        .map(|&frame| f32::from(i16::from_le_bytes(frame)) / 32_768.0)
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    const MONO_16_BIT_16_KHZ: &[u8] =
        &[1, 0, 1, 0, 0x80, 0x3e, 0, 0, 0x00, 0x7d, 0, 0, 2, 0, 16, 0];

    fn wave(chunks: &[(&[u8; 4], &[u8])]) -> Vec<u8> {
        let mut bytes = b"RIFF\0\0\0\0WAVE".to_vec();
        for (name, body) in chunks {
            bytes.extend(*name);
            bytes.extend((body.len() as u32).to_le_bytes());
            bytes.extend(*body);
            if body.len() % 2 == 1 {
                bytes.push(0);
            }
        }
        bytes
    }

    #[test]
    fn samples_keep_their_scale_and_rate_after_an_odd_sized_chunk() {
        let bytes = wave(&[
            (b"LIST", &[7, 7, 7]),
            (b"fmt ", MONO_16_BIT_16_KHZ),
            (b"data", &[0x00, 0x80, 0x00, 0x40, 0x00, 0x00]),
        ]);
        let audio = parse(&bytes).unwrap();
        assert_eq!(audio.sample_rate, 16_000);
        assert_eq!(audio.samples, [-1.0, 0.5, 0.0]);
    }

    #[test]
    fn unusable_recordings_fail_by_cause() {
        let mut stereo = MONO_16_BIT_16_KHZ.to_vec();
        stereo[2] = 2;
        let complete = wave(&[(b"fmt ", MONO_16_BIT_16_KHZ), (b"data", &[0, 0, 0, 0])]);
        let cases = [
            (b"OggS".to_vec(), WaveFailure::NotWave),
            (
                complete[..complete.len() - 1].to_vec(),
                WaveFailure::Truncated,
            ),
            (
                wave(&[(b"fmt ", MONO_16_BIT_16_KHZ), (b"data", &[0, 0, 0])]),
                WaveFailure::Truncated,
            ),
            (wave(&[(b"data", &[0, 0])]), WaveFailure::MissingFormat),
            (
                wave(&[(b"fmt ", MONO_16_BIT_16_KHZ), (b"data", &[])]),
                WaveFailure::MissingSamples,
            ),
            (
                wave(&[(b"fmt ", &stereo), (b"data", &[0, 0, 0, 0])]),
                WaveFailure::UnsupportedFormat {
                    encoding: 1,
                    channels: 2,
                    bits: 16,
                },
            ),
        ];
        for (bytes, expected) in cases {
            assert_eq!(parse(&bytes), Err(expected));
        }
    }
}
