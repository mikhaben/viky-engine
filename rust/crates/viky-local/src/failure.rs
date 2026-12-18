use std::error::Error;
use std::path::{self, Path, PathBuf};
use std::{fmt, io};

#[derive(Debug)]
#[non_exhaustive]
pub enum LocalFailure {
    AssetMissing {
        asset: &'static str,
        path: PathBuf,
    },
    AssetUnreadable {
        asset: &'static str,
        path: PathBuf,
        source: io::Error,
    },
    AssetPathUnsupported {
        asset: &'static str,
        path: PathBuf,
        reason: &'static str,
    },
    RuntimeNotLoaded {
        path: PathBuf,
        reason: String,
    },
    RuntimeSymbolMissing {
        path: PathBuf,
        symbol: String,
        reason: String,
    },
    RuntimeVersionMismatch {
        path: PathBuf,
        required: &'static str,
        actual: String,
    },
    ModelRejected {
        model: &'static str,
        path: PathBuf,
    },
    LexiconEmpty {
        path: PathBuf,
    },
    SampleRateMismatch {
        required: u32,
        actual: u32,
    },
    AudioTooShort {
        minimum: usize,
        actual: usize,
    },
    AudioTooLong {
        maximum: usize,
        actual: usize,
    },
    AudioNotFinite {
        index: usize,
    },
    RecognitionFailed {
        reason: &'static str,
    },
    NothingToSpeak,
    TextContainsNul,
    WordsNotInLexicon {
        words: Vec<String>,
    },
    TextTooDense {
        maximum: usize,
        actual: usize,
    },
    UnknownSpeaker {
        requested: u32,
        available: u32,
    },
    SynthesisFailed {
        reason: &'static str,
    },
}

impl LocalFailure {
    pub fn code(&self) -> &'static str {
        match self {
            Self::AssetMissing { .. } => "local-asset-missing",
            Self::AssetUnreadable { .. } => "local-asset-unreadable",
            Self::AssetPathUnsupported { .. } => "local-asset-path-unsupported",
            Self::RuntimeNotLoaded { .. } => "local-runtime-not-loaded",
            Self::RuntimeSymbolMissing { .. } => "local-runtime-symbol-missing",
            Self::RuntimeVersionMismatch { .. } => "local-runtime-version-mismatch",
            Self::ModelRejected { .. } => "local-model-rejected",
            Self::LexiconEmpty { .. } => "local-lexicon-empty",
            Self::SampleRateMismatch { .. } => "stt-sample-rate-mismatch",
            Self::AudioTooShort { .. } => "stt-audio-too-short",
            Self::AudioTooLong { .. } => "stt-audio-too-long",
            Self::AudioNotFinite { .. } => "stt-audio-not-finite",
            Self::RecognitionFailed { .. } => "stt-local-decode-failed",
            Self::NothingToSpeak => "tts-empty-text",
            Self::TextContainsNul => "tts-text-contains-nul",
            Self::WordsNotInLexicon { .. } => "tts-words-not-in-lexicon",
            Self::TextTooDense { .. } => "tts-text-too-dense",
            Self::UnknownSpeaker { .. } => "tts-unknown-speaker",
            Self::SynthesisFailed { .. } => "tts-local-synthesis-failed",
        }
    }
}

impl fmt::Display for LocalFailure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::AssetMissing { asset, path } => {
                write!(formatter, "the {asset} file {} is missing", name(path))
            }
            Self::AssetUnreadable {
                asset,
                path,
                source,
            } => write!(
                formatter,
                "the {asset} file {} could not be read: {source}",
                name(path)
            ),
            Self::AssetPathUnsupported {
                asset,
                path,
                reason,
            } => write!(formatter, "the {asset} path {} {reason}", name(path)),
            Self::RuntimeNotLoaded { path, .. } => write!(
                formatter,
                "the system loader refused the speech runtime {}",
                name(path)
            ),
            Self::RuntimeSymbolMissing { path, symbol, .. } => write!(
                formatter,
                "the speech runtime {} does not export {symbol}",
                name(path)
            ),
            Self::RuntimeVersionMismatch {
                path,
                required,
                actual,
            } => write!(
                formatter,
                "the speech runtime {} is sherpa-onnx {actual}, required {required}",
                name(path)
            ),
            Self::ModelRejected { model, path } => write!(
                formatter,
                "the speech runtime rejected the {model} model {}; its own log names the cause",
                name(path)
            ),
            Self::LexiconEmpty { path } => write!(
                formatter,
                "the Kokoro lexicon {} contains no pronunciations",
                name(path)
            ),
            Self::SampleRateMismatch { required, actual } => write!(
                formatter,
                "Parakeet requires {required} Hz audio; this take is at {actual} Hz"
            ),
            Self::AudioTooShort { minimum, actual } => write!(
                formatter,
                "Parakeet needs at least {minimum} samples; this take has {actual}"
            ),
            Self::AudioTooLong { maximum, actual } => write!(
                formatter,
                "one decode accepts at most {maximum} samples; this take has {actual} with its \
                 trailing silence"
            ),
            Self::AudioNotFinite { index } => {
                write!(formatter, "audio sample {index} is not a finite number")
            }
            Self::RecognitionFailed { reason } => {
                write!(formatter, "Parakeet did not return a transcript: {reason}")
            }
            Self::NothingToSpeak => formatter.write_str("the text contains no words to speak"),
            Self::TextContainsNul => formatter.write_str("the text contains a NUL character"),
            Self::WordsNotInLexicon { words } => write!(
                formatter,
                "the Kokoro lexicon has no pronunciation for {} word(s) of the text",
                words.len()
            ),
            Self::TextTooDense { maximum, actual } => write!(
                formatter,
                "one part of the text needs up to {actual} Kokoro tokens, allowed {maximum}; \
                 shorten its words or punctuation"
            ),
            Self::UnknownSpeaker {
                requested,
                available,
            } => write!(
                formatter,
                "speaker {requested} does not exist; the Kokoro voices file has {available}, \
                 numbered from 0"
            ),
            Self::SynthesisFailed { reason } => {
                write!(formatter, "Kokoro did not return usable speech: {reason}")
            }
        }
    }
}

fn name(path: &Path) -> path::Display<'_> {
    path.file_name().map_or(path, Path::new).display()
}

impl Error for LocalFailure {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::AssetUnreadable { source, .. } => Some(source),
            Self::AssetMissing { .. }
            | Self::AssetPathUnsupported { .. }
            | Self::RuntimeNotLoaded { .. }
            | Self::RuntimeSymbolMissing { .. }
            | Self::RuntimeVersionMismatch { .. }
            | Self::ModelRejected { .. }
            | Self::LexiconEmpty { .. }
            | Self::SampleRateMismatch { .. }
            | Self::AudioTooShort { .. }
            | Self::AudioTooLong { .. }
            | Self::AudioNotFinite { .. }
            | Self::RecognitionFailed { .. }
            | Self::NothingToSpeak
            | Self::TextContainsNul
            | Self::WordsNotInLexicon { .. }
            | Self::TextTooDense { .. }
            | Self::UnknownSpeaker { .. }
            | Self::SynthesisFailed { .. } => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn messages_name_files_without_their_directory_or_spoken_text() {
        let path = || Path::new("private-home").join("model.file");
        let reason = || "dlopen(private-home/model.file): no such file".to_owned();
        let failures = [
            LocalFailure::AssetMissing {
                asset: "asset",
                path: path(),
            },
            LocalFailure::AssetUnreadable {
                asset: "asset",
                path: path(),
                source: io::ErrorKind::PermissionDenied.into(),
            },
            LocalFailure::AssetPathUnsupported {
                asset: "asset",
                path: path(),
                reason: "is unsupported",
            },
            LocalFailure::RuntimeNotLoaded {
                path: path(),
                reason: reason(),
            },
            LocalFailure::RuntimeSymbolMissing {
                path: path(),
                symbol: "Symbol".to_owned(),
                reason: reason(),
            },
            LocalFailure::RuntimeVersionMismatch {
                path: path(),
                required: "2",
                actual: "1".to_owned(),
            },
            LocalFailure::ModelRejected {
                model: "model",
                path: path(),
            },
            LocalFailure::LexiconEmpty { path: path() },
        ];
        for failure in failures {
            let message = failure.to_string();
            assert!(message.contains("model.file"), "{message}");
            assert!(!message.contains("private-home"), "{message}");
        }

        let unheard = LocalFailure::WordsNotInLexicon {
            words: vec!["secret".to_owned(), "phrase".to_owned()],
        };
        let message = unheard.to_string();
        assert!(message.contains("2 word(s)"), "{message}");
        assert!(!message.contains("secret"), "{message}");
    }
}
