use crate::failure::{Failure, code};
use crate::google;
use crate::json::Json;
use crate::text::{character_count, trimmed};

const REQUEST_TIMEOUT_SECONDS: f64 = 30.0;

const OPENAI_ENDPOINT: &str = "https://api.openai.com/v1/audio/speech";
const OPENAI_REALTIME_ENDPOINT: &str = "wss://api.openai.com/v1/realtime";
const OPENROUTER_ENDPOINT: &str = "https://openrouter.ai/api/v1/audio/speech";
const XAI_ENDPOINT: &str = "https://api.x.ai/v1/tts";
const ELEVENLABS_ENDPOINT: &str = "https://api.elevenlabs.io/v1/text-to-speech";

const OPENAI_CHARACTER_LIMIT: usize = 4_096;
const OPENAI_REALTIME_CHARACTER_LIMIT: usize = 32_000;
const XAI_CHARACTER_LIMIT: usize = 15_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CloudProvider {
    OpenAi,
    OpenRouter,
    XAi,
    ElevenLabs,
    Google,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CloudSelection {
    pub provider: CloudProvider,
    pub model: String,
    pub voice: String,
    pub style: Option<String>,
    pub has_api_key: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CredentialHeader {
    AuthorizationBearer,
    XiApiKey,
    XGoogApiKey,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SynthesisCall {
    pub url: String,
    pub credential: CredentialHeader,
    pub body: String,
    pub timeout_seconds: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub enum SynthesizedAudio {
    ResponseBody {
        file_extension: &'static str,
    },
    Container {
        file_extension: &'static str,
        bytes: Vec<u8>,
    },
    Samples {
        samples: Vec<f32>,
        sample_rate: f64,
    },
}

impl CloudProvider {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::OpenAi => "OpenAI",
            Self::OpenRouter => "OpenRouter",
            Self::XAi => "xAI",
            Self::ElevenLabs => "ElevenLabs",
            Self::Google => "Google",
        }
    }
}

pub fn plan(
    selection: &CloudSelection,
    text: &str,
    requested_voice: Option<&str>,
) -> Result<SynthesisCall, Failure> {
    let provider = selection.provider;
    if !selection.has_api_key {
        return Err(Failure::tts(
            code::MISSING_API_KEY,
            format!(
                "no API key for {}; supply one with the cloud speech selection",
                provider.name()
            ),
        ));
    }
    let voice = trimmed(requested_voice)
        .or_else(|| trimmed(Some(&selection.voice)))
        .or_else(|| default_voice(provider, &selection.model))
        .ok_or_else(|| missing_voice(selection))?;
    check_speakable(text, provider)?;
    let style = trimmed(selection.style.as_deref());
    let model = selection.model.as_str();
    match provider {
        CloudProvider::OpenAi if is_openai_realtime_model(model) => {
            check_input(
                text,
                OPENAI_REALTIME_CHARACTER_LIMIT,
                provider,
                "for the Realtime API",
            )?;
            let trimmed_model = model.trim();
            let url = format!(
                "{OPENAI_REALTIME_ENDPOINT}?model={}",
                percent_encoded(trimmed_model)
            );
            let instructions = style.map(|style| ("instructions", Json::text(style)));
            Ok(call(
                &url,
                CredentialHeader::AuthorizationBearer,
                &speech_body(trimmed_model, text, voice, instructions),
            ))
        }
        CloudProvider::OpenAi => {
            check_input(
                text,
                OPENAI_CHARACTER_LIMIT,
                provider,
                "for /v1/audio/speech",
            )?;
            let instructions = style.map(|style| ("instructions", Json::text(style)));
            Ok(call(
                OPENAI_ENDPOINT,
                CredentialHeader::AuthorizationBearer,
                &speech_body(model, text, voice, instructions),
            ))
        }
        CloudProvider::OpenRouter => {
            let instructions = style
                .filter(|_| is_from_vendor(model, "openai/"))
                .map(|style| ("instructions", Json::text(style)));
            Ok(call(
                OPENROUTER_ENDPOINT,
                CredentialHeader::AuthorizationBearer,
                &speech_body(model, text, voice, instructions),
            ))
        }
        CloudProvider::XAi => {
            check_input(text, XAI_CHARACTER_LIMIT, provider, "for /v1/tts")?;
            let body = Json::object([
                ("text", Json::text(text)),
                ("voice_id", Json::text(voice)),
                ("language", Json::text("auto")),
                (
                    "output_format",
                    Json::object([("codec", Json::text("mp3"))]),
                ),
            ]);
            Ok(call(
                XAI_ENDPOINT,
                CredentialHeader::AuthorizationBearer,
                &body,
            ))
        }
        CloudProvider::ElevenLabs => {
            check_path_segment(voice)?;
            check_input(
                text,
                elevenlabs_character_limit(model),
                provider,
                &format!("for model {model}"),
            )?;
            let url = format!("{ELEVENLABS_ENDPOINT}/{}/stream", percent_encoded(voice));
            let body = Json::object([("text", Json::text(text)), ("model_id", Json::text(model))]);
            Ok(call(&url, CredentialHeader::XiApiKey, &body))
        }
        CloudProvider::Google => {
            check_input(
                &google::styled_input(style, text),
                google::CHARACTER_LIMIT,
                provider,
                "for the Interactions API's 32k-token context",
            )?;
            Ok(call(
                google::ENDPOINT,
                CredentialHeader::XGoogApiKey,
                &google::body(model, text, voice, style),
            ))
        }
    }
}

pub fn read_audio(provider: CloudProvider, response: &[u8]) -> Result<SynthesizedAudio, Failure> {
    match provider {
        CloudProvider::OpenAi
        | CloudProvider::OpenRouter
        | CloudProvider::XAi
        | CloudProvider::ElevenLabs => Ok(SynthesizedAudio::ResponseBody {
            file_extension: "mp3",
        }),
        CloudProvider::Google => google::read_audio(response),
    }
}

fn call(url: &str, credential: CredentialHeader, body: &Json) -> SynthesisCall {
    SynthesisCall {
        url: url.to_owned(),
        credential,
        body: body.write(),
        timeout_seconds: REQUEST_TIMEOUT_SECONDS,
    }
}

fn speech_body(
    model: &str,
    text: &str,
    voice: &str,
    instructions: Option<(&'static str, Json)>,
) -> Json {
    Json::object(
        [
            ("model", Json::text(model)),
            ("input", Json::text(text)),
            ("voice", Json::text(voice)),
            ("response_format", Json::text("mp3")),
        ]
        .into_iter()
        .chain(instructions),
    )
}

fn default_voice(provider: CloudProvider, model: &str) -> Option<&'static str> {
    match provider {
        CloudProvider::OpenAi => Some("alloy"),
        CloudProvider::XAi => Some("eve"),
        CloudProvider::OpenRouter if is_from_vendor(model, "openai/") => Some("alloy"),
        CloudProvider::OpenRouter if is_from_vendor(model, "x-ai/") => Some("eve"),
        CloudProvider::OpenRouter | CloudProvider::ElevenLabs | CloudProvider::Google => None,
    }
}

fn is_from_vendor(model: &str, vendor: &str) -> bool {
    model.to_ascii_lowercase().starts_with(vendor)
}

fn is_openai_realtime_model(model: &str) -> bool {
    model
        .trim()
        .to_ascii_lowercase()
        .starts_with("gpt-realtime")
}

fn elevenlabs_character_limit(model: &str) -> usize {
    match model.to_ascii_lowercase().as_str() {
        "eleven_flash_v2_5" | "eleven_turbo_v2_5" => 40_000,
        "eleven_multilingual_v2" => 10_000,
        _ => 5_000,
    }
}

fn check_speakable(text: &str, provider: CloudProvider) -> Result<(), Failure> {
    if trimmed(Some(text)).is_some() {
        return Ok(());
    }
    Err(Failure::tts(
        code::EMPTY_TEXT,
        format!(
            "there is nothing for {} to speak: TTSRequest.text is empty",
            provider.name()
        ),
    ))
}

fn check_input(
    text: &str,
    limit: usize,
    provider: CloudProvider,
    detail: &str,
) -> Result<(), Failure> {
    let count = character_count(text);
    if count <= limit {
        return Ok(());
    }
    Err(Failure::tts(
        code::INPUT_TOO_LONG,
        format!(
            "{} accepts at most {limit} characters per request {detail}; this text is {count}. \
             Speak it in shorter pieces.",
            provider.name()
        ),
    ))
}

fn check_path_segment(voice: &str) -> Result<(), Failure> {
    if !voice.contains(['/', '?', '#']) && voice != "." && voice != ".." {
        return Ok(());
    }
    Err(no_voice(
        CloudProvider::ElevenLabs,
        &format!(
            "\"{voice}\" is not a voice id — it would change which URL the request goes to. \
             Paste the id alone, not a URL or a path."
        ),
    ))
}

fn missing_voice(selection: &CloudSelection) -> Failure {
    let detail = match selection.provider {
        CloudProvider::OpenRouter => format!(
            "the voice roster for {} belongs to the vendor it routes to, and this engine has no \
             default for it. Pass the voice id that model accepts.",
            selection.model
        ),
        CloudProvider::Google => "Gemini's speech config requires one of its prebuilt voice \
             names and documents no default. Pass one as TTSRequest.voice or in the selection."
            .to_owned(),
        CloudProvider::OpenAi | CloudProvider::XAi | CloudProvider::ElevenLabs => {
            "its voice ids are account-specific, so there is no default to fall back to. Pick \
             one from the account's voices."
                .to_owned()
        }
    };
    no_voice(selection.provider, &detail)
}

fn no_voice(provider: CloudProvider, detail: &str) -> Failure {
    Failure::tts(
        code::NO_VOICE,
        format!("no voice is selected for {} — {detail}", provider.name()),
    )
}

fn percent_encoded(segment: &str) -> String {
    let mut encoded = String::with_capacity(segment.len());
    for byte in segment.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            encoded.push(char::from(byte));
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}
