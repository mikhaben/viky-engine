use std::borrow::Cow;

const COMPRESSION_FLOOR_SECONDS: f64 = 5.0;
const COMPRESSION_FLOOR_BYTES: u64 = 200 * 1024;
const WAV_HEADER_BYTES: u64 = 44;
const PCM16_BYTES: u64 = 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AudioFormat {
    Wav,
    AacM4a,
    RawPcm16,
}

impl AudioFormat {
    pub fn filename(self) -> &'static str {
        match self {
            AudioFormat::Wav => "audio.wav",
            AudioFormat::AacM4a => "audio.m4a",
            AudioFormat::RawPcm16 => "audio.pcm",
        }
    }

    pub fn mime_type(self) -> &'static str {
        match self {
            AudioFormat::Wav => "audio/wav",
            AudioFormat::AacM4a => "audio/m4a",
            AudioFormat::RawPcm16 => "application/octet-stream",
        }
    }

    pub(crate) fn for_container_upload(
        sample_count: usize,
        sample_rate: f64,
        compress: bool,
    ) -> Self {
        let seconds = sample_count as f64 / sample_rate;
        let wav_bytes = WAV_HEADER_BYTES + sample_count as u64 * PCM16_BYTES;
        if compress && seconds >= COMPRESSION_FLOOR_SECONDS && wav_bytes >= COMPRESSION_FLOOR_BYTES
        {
            AudioFormat::AacM4a
        } else {
            AudioFormat::Wav
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FormField {
    name: Cow<'static, str>,
    value: String,
}

impl FormField {
    pub fn new(name: impl Into<Cow<'static, str>>, value: &str) -> Self {
        Self {
            name: name.into(),
            value: value.replace("\r\n", " ").replace(['\r', '\n'], " "),
        }
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn value(&self) -> &str {
        &self.value
    }
}

pub fn encode_pcm16(samples: &[f32]) -> Vec<u8> {
    let mut pcm = Vec::with_capacity(samples.len().saturating_mul(PCM16_BYTES as usize));
    append_pcm16(&mut pcm, samples);
    pcm
}

fn append_pcm16(out: &mut Vec<u8>, samples: &[f32]) {
    for &sample in samples {
        let level = if sample.is_nan() {
            0.0
        } else {
            sample.clamp(-1.0, 1.0)
        };
        out.extend_from_slice(&((level * 32_767.0) as i16).to_le_bytes());
    }
}

pub fn encode_wav(samples: &[f32], sample_rate: f64) -> Vec<u8> {
    let rate = sample_rate.round() as u32;
    let data_len = samples.len().saturating_mul(PCM16_BYTES as usize);
    let data_bytes = u32::try_from(data_len).unwrap_or(u32::MAX);
    let riff_bytes = u32::try_from(data_len as u64 + WAV_HEADER_BYTES - 8).unwrap_or(u32::MAX);
    let mut wav = Vec::with_capacity(data_len + WAV_HEADER_BYTES as usize);
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&riff_bytes.to_le_bytes());
    wav.extend_from_slice(b"WAVEfmt ");
    wav.extend_from_slice(&16_u32.to_le_bytes());
    wav.extend_from_slice(&1_u16.to_le_bytes());
    wav.extend_from_slice(&1_u16.to_le_bytes());
    wav.extend_from_slice(&rate.to_le_bytes());
    wav.extend_from_slice(&rate.saturating_mul(PCM16_BYTES as u32).to_le_bytes());
    wav.extend_from_slice(&(PCM16_BYTES as u16).to_le_bytes());
    wav.extend_from_slice(&16_u16.to_le_bytes());
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&data_bytes.to_le_bytes());
    append_pcm16(&mut wav, samples);
    wav
}

pub fn multipart_body(
    boundary: &str,
    fields: &[FormField],
    format: AudioFormat,
    audio: &[u8],
) -> Vec<u8> {
    let mut body = Vec::with_capacity(audio.len() + 1024);
    for field in fields {
        body.extend_from_slice(
            format!(
                "--{boundary}\r\nContent-Disposition: form-data; name=\"{}\"\r\n\r\n{}\r\n",
                field.name(),
                field.value()
            )
            .as_bytes(),
        );
    }
    body.extend_from_slice(
        format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{}\"\r\n\
             Content-Type: {}\r\n\r\n",
            format.filename(),
            format.mime_type()
        )
        .as_bytes(),
    );
    body.extend_from_slice(audio);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    body
}
