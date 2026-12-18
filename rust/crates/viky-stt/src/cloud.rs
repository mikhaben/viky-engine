use std::borrow::Cow;
use std::fmt;

use crate::failure::{Failure, code};
use crate::hints::{
    HintsSnapshot, LanguageSupport, PromptTerms, cleaned_terms, compose_prompt, keyterms,
};
use crate::json::Json;
use crate::payload::{AudioFormat, FormField};
use crate::segments::{DEFAULT_SEGMENT_SECONDS, LONGEST_SEGMENT_SECONDS};
use crate::transport::snippet;

const MEBIBYTE: u64 = 1024 * 1024;
const KEYTERM_LIMIT: usize = 100;
const TRANSCRIPTIONS_PATH: &str = "/audio/transcriptions";

const ELEVEN_LABS_URL: &str = "https://api.elevenlabs.io/v1/speech-to-text";
const ELEVEN_LABS_DEFAULT_MODEL: &str = "scribe_v2";
const ELEVEN_LABS_UPLOAD_BYTES: u64 = 5 * 1024 * MEBIBYTE;
const ELEVEN_LABS_SAMPLE_RATE: f64 = 16_000.0;

const XAI_URL: &str = "https://api.x.ai/v1/stt";
const XAI_UPLOAD_BYTES: u64 = 500 * MEBIBYTE;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CredentialHeader {
    AuthorizationBearer,
    XiApiKey,
}

#[derive(Clone, PartialEq, Eq)]
pub struct Endpoint {
    scheme: String,
    authority: String,
    path: String,
    query: Option<String>,
}

impl Endpoint {
    pub fn parse(url: &str) -> Result<Self, Failure> {
        let invalid = || {
            Failure::new(
                code::INVALID_URL,
                "the transcription endpoint must be an http or https URL with a host",
            )
        };
        let url = url.trim();
        if url.contains(|character: char| character.is_whitespace() || character.is_control()) {
            return Err(invalid());
        }
        let (scheme, rest) = url.split_once("://").ok_or_else(invalid)?;
        let scheme = scheme.to_ascii_lowercase();
        let without_fragment = rest.split('#').next().unwrap_or(rest);
        let (location, query) = match without_fragment.split_once('?') {
            Some((location, query)) => (location, Some(query.to_owned())),
            None => (without_fragment, None),
        };
        let (authority, path) = match location.find('/') {
            Some(slash) => location.split_at(slash),
            None => (location, ""),
        };
        let host = authority.rsplit('@').next().unwrap_or(authority);
        if !matches!(scheme.as_str(), "http" | "https") || host.is_empty() || host.starts_with(':')
        {
            return Err(invalid());
        }
        Ok(Self {
            scheme,
            authority: authority.to_owned(),
            path: path.to_owned(),
            query,
        })
    }

    pub fn url(&self) -> String {
        let query = self
            .query
            .as_ref()
            .map_or_else(String::new, |query| format!("?{query}"));
        format!("{}://{}{}{query}", self.scheme, self.authority, self.path)
    }

    pub fn redacted(&self) -> String {
        let host = self.authority.rsplit('@').next().unwrap_or(&self.authority);
        format!("{}://{host}{}", self.scheme, self.path)
    }

    fn transcriptions(mut self) -> Self {
        let trimmed = self.path.trim_end_matches('/').len();
        self.path.truncate(trimmed);
        if !self
            .path
            .to_ascii_lowercase()
            .ends_with(TRANSCRIPTIONS_PATH)
        {
            self.path.push_str(TRANSCRIPTIONS_PATH);
        }
        self
    }
}

impl fmt::Debug for Endpoint {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_tuple("Endpoint")
            .field(&self.redacted())
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VocabularyChannel {
    Prompt,
    RepeatedField {
        name: Cow<'static, str>,
        limit: Option<usize>,
    },
    Unsupported,
}

#[derive(Debug, Clone, PartialEq)]
pub struct WireDescriptor {
    pub name: Cow<'static, str>,
    pub base_url: Option<Cow<'static, str>>,
    pub language_field: Cow<'static, str>,
    pub languages: LanguageSupport,
    pub prompt_field: Option<Cow<'static, str>>,
    pub prompt_character_limit: Option<usize>,
    pub vocabulary: VocabularyChannel,
    pub upload_byte_ceiling: Option<u64>,
    pub requires_key: bool,
    pub segment_seconds: f64,
}

impl WireDescriptor {
    pub fn open_ai() -> Self {
        Self {
            name: "OpenAI".into(),
            base_url: Some("https://api.openai.com/v1".into()),
            language_field: "languages[]".into(),
            vocabulary: VocabularyChannel::RepeatedField {
                name: "keywords[]".into(),
                limit: None,
            },
            upload_byte_ceiling: Some(25 * MEBIBYTE),
            requires_key: true,
            ..Self::custom()
        }
    }

    pub fn groq() -> Self {
        Self {
            name: "Groq".into(),
            base_url: Some("https://api.groq.com/openai/v1".into()),
            prompt_character_limit: Some(890),
            upload_byte_ceiling: Some(25 * MEBIBYTE),
            requires_key: true,
            ..Self::custom()
        }
    }

    pub fn mistral() -> Self {
        Self {
            name: "Mistral".into(),
            base_url: Some("https://api.mistral.ai/v1".into()),
            languages: LanguageSupport::only([
                "en", "zh", "hi", "es", "ar", "fr", "pt", "ru", "de", "ja", "ko", "it", "nl",
            ]),
            prompt_field: None,
            vocabulary: VocabularyChannel::RepeatedField {
                name: "context_bias".into(),
                limit: Some(100),
            },
            requires_key: true,
            segment_seconds: LONGEST_SEGMENT_SECONDS,
            ..Self::custom()
        }
    }

    pub fn open_router() -> Self {
        Self {
            name: "OpenRouter".into(),
            base_url: Some("https://openrouter.ai/api/v1".into()),
            prompt_field: None,
            vocabulary: VocabularyChannel::Unsupported,
            upload_byte_ceiling: Some(25 * MEBIBYTE),
            requires_key: true,
            ..Self::custom()
        }
    }

    pub fn fireworks() -> Self {
        Self {
            name: "Fireworks".into(),
            base_url: Some("https://api.fireworks.ai/inference/v1".into()),
            upload_byte_ceiling: Some(100 * MEBIBYTE),
            requires_key: true,
            ..Self::custom()
        }
    }

    pub fn custom() -> Self {
        Self {
            name: "the custom endpoint".into(),
            base_url: None,
            language_field: "language".into(),
            languages: LanguageSupport::any(),
            prompt_field: Some("prompt".into()),
            prompt_character_limit: None,
            vocabulary: VocabularyChannel::Prompt,
            upload_byte_ceiling: None,
            requires_key: false,
            segment_seconds: DEFAULT_SEGMENT_SECONDS,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
enum Provider {
    OpenAiCompatible {
        descriptor: Box<WireDescriptor>,
        model: String,
    },
    ElevenLabs {
        model: String,
    },
    Xai,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CloudRoute {
    provider: Provider,
    endpoint: Endpoint,
}

#[derive(Debug, Clone, PartialEq)]
pub struct UploadRequest {
    pub endpoint: Endpoint,
    pub credential: Option<CredentialHeader>,
    pub fields: Vec<FormField>,
    pub format: AudioFormat,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ProviderText {
    pub(crate) text: String,
    pub(crate) language: Option<String>,
}

impl CloudRoute {
    pub fn open_ai_compatible(
        descriptor: WireDescriptor,
        base_url: Option<&str>,
        model: &str,
    ) -> Result<Self, Failure> {
        let base = base_url.or(descriptor.base_url.as_deref()).unwrap_or("");
        let endpoint = Endpoint::parse(base)?.transcriptions();
        Ok(Self {
            endpoint,
            provider: Provider::OpenAiCompatible {
                descriptor: Box::new(descriptor),
                model: model.to_owned(),
            },
        })
    }

    pub fn eleven_labs(model: Option<&str>) -> Result<Self, Failure> {
        Ok(Self {
            endpoint: Endpoint::parse(ELEVEN_LABS_URL)?,
            provider: Provider::ElevenLabs {
                model: model.unwrap_or(ELEVEN_LABS_DEFAULT_MODEL).to_owned(),
            },
        })
    }

    pub fn xai() -> Result<Self, Failure> {
        Ok(Self {
            endpoint: Endpoint::parse(XAI_URL)?,
            provider: Provider::Xai,
        })
    }

    pub fn name(&self) -> &str {
        match &self.provider {
            Provider::OpenAiCompatible { descriptor, .. } => &descriptor.name,
            Provider::ElevenLabs { .. } => "ElevenLabs",
            Provider::Xai => "xAI",
        }
    }

    pub fn endpoint(&self) -> &Endpoint {
        &self.endpoint
    }

    pub fn requires_key(&self) -> bool {
        match &self.provider {
            Provider::OpenAiCompatible { descriptor, .. } => descriptor.requires_key,
            Provider::ElevenLabs { .. } | Provider::Xai => true,
        }
    }

    pub fn segment_seconds(&self) -> f64 {
        match &self.provider {
            Provider::OpenAiCompatible { descriptor, .. } => descriptor.segment_seconds,
            Provider::ElevenLabs { .. } => LONGEST_SEGMENT_SECONDS,
            Provider::Xai => DEFAULT_SEGMENT_SECONDS,
        }
    }

    pub fn upload_byte_ceiling(&self) -> Option<u64> {
        match &self.provider {
            Provider::OpenAiCompatible { descriptor, .. } => descriptor.upload_byte_ceiling,
            Provider::ElevenLabs { .. } => Some(ELEVEN_LABS_UPLOAD_BYTES),
            Provider::Xai => Some(XAI_UPLOAD_BYTES),
        }
    }

    pub fn required_sample_rate(&self) -> Option<f64> {
        match &self.provider {
            Provider::ElevenLabs { .. } => Some(ELEVEN_LABS_SAMPLE_RATE),
            Provider::OpenAiCompatible { .. } | Provider::Xai => None,
        }
    }

    pub fn audio_format(
        &self,
        sample_count: usize,
        sample_rate: f64,
        compress: bool,
    ) -> AudioFormat {
        match &self.provider {
            Provider::ElevenLabs { .. } => AudioFormat::RawPcm16,
            Provider::OpenAiCompatible { .. } | Provider::Xai => {
                AudioFormat::for_container_upload(sample_count, sample_rate, compress)
            }
        }
    }

    pub fn request(
        &self,
        hints: &HintsSnapshot,
        format: AudioFormat,
        credential_available: bool,
    ) -> UploadRequest {
        let header = match &self.provider {
            Provider::ElevenLabs { .. } => CredentialHeader::XiApiKey,
            Provider::OpenAiCompatible { .. } | Provider::Xai => {
                CredentialHeader::AuthorizationBearer
            }
        };
        UploadRequest {
            endpoint: self.endpoint.clone(),
            credential: credential_available.then_some(header),
            fields: self.fields(hints),
            format,
        }
    }

    fn fields(&self, hints: &HintsSnapshot) -> Vec<FormField> {
        match &self.provider {
            Provider::OpenAiCompatible { descriptor, model } => {
                open_ai_compatible_fields(descriptor, model, hints)
            }
            Provider::ElevenLabs { model } => {
                let mut fields = vec![FormField::new("model_id", model)];
                if let Some(language) = LanguageSupport::any().resolve(hints.language()) {
                    fields.push(FormField::new("language_code", &language));
                }
                fields.push(FormField::new("file_format", "pcm_s16le_16"));
                let terms = keyterms(hints.terms(), KEYTERM_LIMIT);
                fields.extend(terms.iter().map(|term| FormField::new("keyterms", term)));
                fields
            }
            Provider::Xai => {
                let mut fields = Vec::new();
                if let Some(language) = LanguageSupport::any().resolve(hints.language()) {
                    fields.push(FormField::new("language", &language));
                }
                let terms = keyterms(hints.terms(), KEYTERM_LIMIT);
                fields.extend(terms.iter().map(|term| FormField::new("keyterm", term)));
                fields
            }
        }
    }

    pub(crate) fn parse_response(&self, body: &[u8]) -> Result<ProviderText, Failure> {
        let language_field = match &self.provider {
            Provider::OpenAiCompatible { .. } => Some("language"),
            Provider::ElevenLabs { .. } => Some("language_code"),
            Provider::Xai => None,
        };
        parse_transcription(body, language_field).ok_or_else(|| {
            let source = match &self.provider {
                Provider::OpenAiCompatible { .. } => self.endpoint.redacted(),
                Provider::ElevenLabs { .. } | Provider::Xai => self.name().to_owned(),
            };
            Failure::new(
                code::BAD_RESPONSE,
                format!(
                    "{source} answered 2xx with a body that is not a transcription \
                     (no \"text\" field)"
                ),
            )
            .with_underlying(snippet(body))
        })
    }
}

fn open_ai_compatible_fields(
    descriptor: &WireDescriptor,
    model: &str,
    hints: &HintsSnapshot,
) -> Vec<FormField> {
    let mut fields = vec![FormField::new("model", model)];
    if let Some(language) = descriptor.languages.resolve(hints.language()) {
        fields.push(FormField::new(descriptor.language_field.clone(), &language));
    }
    let prompt_terms = match descriptor.vocabulary {
        VocabularyChannel::Prompt => PromptTerms::Include,
        VocabularyChannel::RepeatedField { .. } | VocabularyChannel::Unsupported => {
            PromptTerms::Omit
        }
    };
    if let Some(field) = &descriptor.prompt_field
        && let Some(prompt) = compose_prompt(hints, prompt_terms, descriptor.prompt_character_limit)
    {
        fields.push(FormField::new(field.clone(), &prompt));
    }
    if let VocabularyChannel::RepeatedField { name, limit } = &descriptor.vocabulary {
        let terms = cleaned_terms(hints.terms());
        let kept = limit.unwrap_or(terms.len());
        fields.extend(
            terms
                .iter()
                .take(kept)
                .map(|term| FormField::new(name.clone(), term)),
        );
    }
    fields
}

fn parse_transcription(body: &[u8], language_field: Option<&str>) -> Option<ProviderText> {
    let root = Json::parse(body)?;
    let text = root.get("text")?.as_str()?.trim().to_owned();
    let language = match language_field.and_then(|field| root.get(field)) {
        None | Some(Json::Null) => None,
        Some(value) => Some(value.as_str()?.to_owned()),
    };
    Some(ProviderText { text, language })
}
