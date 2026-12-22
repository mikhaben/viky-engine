use crate::base64;
use crate::cloud::SynthesizedAudio;
use crate::failure::{Failure, code};
use crate::json::Json;

pub(crate) const ENDPOINT: &str = "https://generativelanguage.googleapis.com/v1beta/interactions";
pub(crate) const CHARACTER_LIMIT: usize = 32_000;

const INLINE_STYLE_MODELS: [&str; 3] = [
    "gemini-2.5-flash-preview-tts",
    "gemini-2.5-pro-preview-tts",
    "gemini-3.1-flash-tts-preview",
];
const DEFAULT_SAMPLE_RATE: i64 = 24_000;
const MOST_CHANNELS: i64 = 8;
const LARGEST_EXACT_INTEGER: f64 = 9_007_199_254_740_992.0;

pub(crate) fn styled_input(style: Option<&str>, text: &str) -> String {
    match style {
        Some(style) => format!(
            "Say in the following style, without reading this instruction aloud — {style}: {text}"
        ),
        None => text.to_owned(),
    }
}

pub(crate) fn body(model: &str, text: &str, voice: &str, style: Option<&str>) -> Json {
    let input = if INLINE_STYLE_MODELS.contains(&model) {
        Json::text(styled_input(style, text))
    } else {
        structured_input(text, style)
    };
    let speech_config = Json::Array(vec![Json::object([("voice", Json::text(voice))])]);
    Json::object([
        ("model", Json::text(model)),
        ("input", input),
        ("stream", Json::Bool(true)),
        (
            "response_format",
            Json::object([("type", Json::text("audio"))]),
        ),
        (
            "generation_config",
            Json::object([("speech_config", speech_config)]),
        ),
    ])
}

pub(crate) fn read_audio(response: &[u8]) -> Result<SynthesizedAudio, Failure> {
    let envelope = Json::parse(response).ok_or_else(unreadable_envelope)?;
    let block = find_audio(&envelope)?.ok_or_else(|| {
        Failure::tts(
            code::NO_AUDIO,
            "Google answered 2xx but the response carried no audio block \
             (no steps[].content[] of type \"audio\", and no output_audio)",
        )
    })?;
    let bytes = base64::decode(&block.data)
        .filter(|bytes| !bytes.is_empty())
        .ok_or_else(|| {
            let state = if block.data.is_empty() {
                "an empty"
            } else {
                "an undecodable"
            };
            Failure::tts(
                code::EMPTY_AUDIO,
                format!("Google's audio block carried {state} base64 payload"),
            )
        })?;
    let mime = block.mime_type.as_deref().unwrap_or("").to_lowercase();
    let is_headerless = mime.is_empty() || mime.contains("l16") || mime.contains("pcm");
    if !is_headerless {
        return Ok(SynthesizedAudio::Container {
            file_extension: container_extension(&mime),
            bytes,
        });
    }
    let sample_rate = block
        .sample_rate
        .or_else(|| declared_rate(&mime))
        .unwrap_or(DEFAULT_SAMPLE_RATE);
    read_samples(&bytes, block.channels.unwrap_or(1), sample_rate)
}

fn structured_input(text: &str, style: Option<&str>) -> Json {
    let annotations = style.map(|style| {
        let annotation = Json::object([
            ("type", Json::text("speech_metadata")),
            ("style", Json::text(style)),
        ]);
        ("annotations", Json::Array(vec![annotation]))
    });
    let item = Json::object(
        [("type", Json::text("text")), ("text", Json::text(text))]
            .into_iter()
            .chain(annotations),
    );
    Json::Array(vec![Json::object([
        ("type", Json::text("user_input")),
        ("content", Json::Array(vec![item])),
    ])])
}

struct AudioBlock {
    data: String,
    mime_type: Option<String>,
    sample_rate: Option<i64>,
    channels: Option<i64>,
}

fn find_audio(envelope: &Json) -> Result<Option<AudioBlock>, Failure> {
    if !matches!(envelope, Json::Object(_)) {
        return Err(unreadable_envelope());
    }
    for step in items(envelope.field("steps"))?.iter().rev() {
        for block in items(step.field("content"))?.iter().rev() {
            if text_field(block, "type")?.as_deref() == Some("audio")
                && let Some(audio) = audio_block(block)?
            {
                return Ok(Some(audio));
            }
        }
    }
    match envelope.field("output_audio") {
        Some(block) => audio_block(block),
        None => Ok(None),
    }
}

fn audio_block(block: &Json) -> Result<Option<AudioBlock>, Failure> {
    let Some(data) = text_field(block, "data")? else {
        return Ok(None);
    };
    Ok(Some(AudioBlock {
        data,
        mime_type: text_field(block, "mime_type")?,
        sample_rate: integer_field(block, "sample_rate")?,
        channels: integer_field(block, "channels")?,
    }))
}

fn items(value: Option<&Json>) -> Result<&[Json], Failure> {
    match value {
        None => Ok(&[]),
        Some(Json::Array(items)) => Ok(items),
        Some(_) => Err(unreadable_envelope()),
    }
}

fn text_field(block: &Json, name: &str) -> Result<Option<String>, Failure> {
    match block.field(name) {
        None => Ok(None),
        Some(Json::Text(text)) => Ok(Some(text.clone())),
        Some(_) => Err(unreadable_envelope()),
    }
}

fn integer_field(block: &Json, name: &str) -> Result<Option<i64>, Failure> {
    match block.field(name) {
        None => Ok(None),
        Some(Json::Number(number))
            if number.fract() == 0.0 && number.abs() <= LARGEST_EXACT_INTEGER =>
        {
            Ok(Some(*number as i64))
        }
        Some(_) => Err(unreadable_envelope()),
    }
}

fn read_samples(
    bytes: &[u8],
    channels: i64,
    sample_rate: i64,
) -> Result<SynthesizedAudio, Failure> {
    if !(1..=MOST_CHANNELS).contains(&channels) {
        return Err(Failure::tts(
            code::UNSUPPORTED_BUFFER,
            format!(
                "Google's audio block declares channels={channels}; this decoder reads \
                 1–{MOST_CHANNELS}"
            ),
        ));
    }
    if sample_rate <= 0 {
        return Err(Failure::tts(
            code::UNSUPPORTED_BUFFER,
            format!(
                "Google's audio block declares sample_rate={sample_rate}, which is not a rate \
                 its audio can be played or measured at"
            ),
        ));
    }
    let samples: Vec<f32> = bytes
        .chunks_exact(channels as usize * 2)
        .map(|frame| {
            let sum: f32 = frame
                .as_chunks::<2>()
                .0
                .iter()
                .map(|&sample| normalized(i16::from_le_bytes(sample)))
                .sum();
            sum / channels as f32
        })
        .collect();
    if samples.is_empty() {
        return Err(Failure::tts(
            code::EMPTY_AUDIO,
            format!(
                "Google's audio block carried {} bytes, which is less than one frame of \
                 {channels}-channel 16-bit PCM",
                bytes.len()
            ),
        ));
    }
    Ok(SynthesizedAudio::Samples {
        samples,
        sample_rate: sample_rate as f64,
    })
}

fn normalized(sample: i16) -> f32 {
    (f32::from(sample) / f32::from(i16::MAX)).max(-1.0)
}

fn declared_rate(mime: &str) -> Option<i64> {
    mime.split(';').find_map(|parameter| {
        let (name, value) = parameter.split_once('=')?;
        (name.trim() == "rate").then(|| value.trim().parse().ok())?
    })
}

fn container_extension(mime: &str) -> &'static str {
    let contains = |name: &str| mime.contains(name);
    if contains("mpeg") || contains("mp3") {
        "mp3"
    } else if contains("aac") || contains("mp4") {
        "m4a"
    } else if contains("ogg") || contains("opus") {
        "ogg"
    } else if contains("flac") {
        "flac"
    } else {
        "wav"
    }
}

fn unreadable_envelope() -> Failure {
    Failure::tts(
        code::BAD_RESPONSE,
        "Google answered 2xx with a body that is not an Interactions response \
         (no decodable \"steps\" or \"output_audio\")",
    )
}
