use std::collections::{BTreeSet, HashSet};
use std::sync::Arc;

use crate::text::{cluster_count, clusters, lowercased};

const KEYTERM_MAX_CHARACTERS: usize = 50;
const KEYTERM_MAX_WORDS: usize = 5;
const KEYTERM_REJECTED: [char; 7] = ['<', '>', '{', '}', '[', ']', '\\'];

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Hints {
    pub language: Option<String>,
    pub context: String,
    pub terms: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HintsSnapshot(Arc<Hints>);

impl HintsSnapshot {
    pub fn freeze(hints: &Hints) -> Self {
        Self(Arc::new(hints.clone()))
    }

    pub fn language(&self) -> Option<&str> {
        self.0.language.as_deref()
    }

    pub fn context(&self) -> &str {
        &self.0.context
    }

    pub fn terms(&self) -> &[String] {
        &self.0.terms
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LanguageSupport {
    codes: Option<BTreeSet<String>>,
    default_code: Option<String>,
}

impl LanguageSupport {
    pub fn any() -> Self {
        Self {
            codes: None,
            default_code: None,
        }
    }

    pub fn only<Code: AsRef<str>>(codes: impl IntoIterator<Item = Code>) -> Self {
        Self {
            codes: Some(
                codes
                    .into_iter()
                    .map(|code| lowercased(code.as_ref()))
                    .collect(),
            ),
            default_code: None,
        }
    }

    pub fn without_detection(mut self, default_code: &str) -> Self {
        self.default_code = Some(lowercased(default_code));
        self
    }

    pub fn supports(&self, code: &str) -> bool {
        self.codes
            .as_ref()
            .is_none_or(|codes| codes.contains(&lowercased(code)))
    }

    pub fn resolve(&self, hint: Option<&str>) -> Option<String> {
        hint.map(str::trim)
            .filter(|code| !code.is_empty() && self.supports(code))
            .map(lowercased)
            .or_else(|| self.default_code.clone())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PromptTerms {
    Include,
    Omit,
}

pub fn compose_prompt(
    hints: &HintsSnapshot,
    terms: PromptTerms,
    character_limit: Option<usize>,
) -> Option<String> {
    let context = hints.context().trim();
    let terms = match terms {
        PromptTerms::Include => cleaned_terms(hints.terms()).join(", "),
        PromptTerms::Omit => String::new(),
    };
    if context.is_empty() && terms.is_empty() {
        return None;
    }
    let prompt = [primer(hints.language()).unwrap_or(""), context, &terms]
        .into_iter()
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    let prompt = match character_limit {
        Some(limit) => trimmed_from_head(&prompt, limit).to_owned(),
        None => prompt,
    };
    (!prompt.is_empty()).then_some(prompt)
}

fn trimmed_from_head(text: &str, limit: usize) -> &str {
    let characters = clusters(text);
    if characters.len() <= limit {
        return text;
    }
    if limit == 0 {
        return "";
    }
    let first_kept = characters.len() - limit;
    let head: usize = characters[..first_kept]
        .iter()
        .map(|cluster| cluster.len())
        .sum();
    let tail = &text[head..];
    if is_prompt_boundary(characters[first_kept - 1]) {
        return tail.trim();
    }
    let Some(boundary) = characters[first_kept..]
        .iter()
        .position(|cluster| is_prompt_boundary(cluster))
    else {
        return tail;
    };
    let skipped: usize = characters[first_kept..=first_kept + boundary]
        .iter()
        .map(|cluster| cluster.len())
        .sum();
    let advanced = tail[skipped..].trim();
    if advanced.is_empty() { tail } else { advanced }
}

fn is_prompt_boundary(cluster: &str) -> bool {
    cluster.chars().next().is_some_and(|character| {
        character.is_whitespace() || matches!(character, ',' | '、' | '，' | '。' | '！' | '？')
    })
}

pub fn cleaned_terms(terms: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    terms
        .iter()
        .map(|term| term.trim())
        .filter(|term| !term.is_empty() && seen.insert(lowercased(term)))
        .map(str::to_owned)
        .collect()
}

pub fn keyterms(terms: &[String], limit: usize) -> Vec<String> {
    cleaned_terms(terms)
        .into_iter()
        .filter(|term| {
            cluster_count(term) <= KEYTERM_MAX_CHARACTERS
                && term.split_whitespace().count() <= KEYTERM_MAX_WORDS
                && !term.contains(KEYTERM_REJECTED)
        })
        .take(limit)
        .collect()
}

fn primer(language: Option<&str>) -> Option<&'static str> {
    Some(match lowercased(language?).as_str() {
        "en" => "Hello there, how's your day going so far?",
        "es" => "Hola, ¿qué tal va tu día hasta ahora?",
        "fr" => "Bonjour, comment se passe ta journée ?",
        "de" => "Hallo, wie läuft dein Tag bisher?",
        "it" => "Ciao, come sta andando la tua giornata?",
        "pt" => "Olá, como vai o seu dia até agora?",
        "nl" => "Hallo, hoe gaat je dag tot nu toe?",
        "pl" => "Cześć, jak ci dzisiaj mija dzień?",
        "sv" => "Hej, hur har din dag varit hittills?",
        "uk" => "Привіт, як у тебе справи сьогодні?",
        "ru" => "Привет, как у тебя дела сегодня?",
        "tr" => "Merhaba, günün nasıl geçiyor?",
        "ar" => "مرحبًا، كيف يسير يومك حتى الآن؟",
        "hi" => "नमस्ते, आपका दिन अब तक कैसा रहा?",
        "zh" => "你好，今天过得怎么样？",
        "ja" => "こんにちは、今日の調子はどうですか？",
        "ko" => "안녕하세요, 오늘 하루 어떻게 지내세요?",
        _ => return None,
    })
}
