use std::collections::BTreeMap;
use std::error::Error;
use std::fs::{self, File};
use std::io::{self, ErrorKind};
use std::num::NonZeroU32;
use std::path::{Component, Path, PathBuf};
use std::{env, fmt};

use crate::audio::MonoAudio;
use crate::recognizer::RecognizerFiles;
use crate::sha256::hex_digest;
use crate::synthesizer::SynthesizerFiles;
use crate::wave::{self, WaveFailure};

const CHECKSUMS: &str = "SHA256SUMS";
const EXPECTATIONS: &str = "expected.txt";
const RECORDING: &str = "recording.wav";
const RUNTIME_DIRECTORY: &str = "runtime";
const RECOGNIZER_DIRECTORY: &str = "parakeet";
const SYNTHESIZER_DIRECTORY: &str = "kokoro";

const SPOKEN_WORDS: &str = "spoken_words";
const LANGUAGE: &str = "language";
const REFERENCE_TEXT: &str = "reference_text";
const SPEECH_SAMPLE_RATE: &str = "speech_sample_rate";

#[derive(Debug)]
pub struct Fixture {
    pub runtime_library: PathBuf,
    pub recognizer: RecognizerFiles,
    pub synthesizer: SynthesizerFiles,
    pub recording: MonoAudio,
    pub expected: Expectations,
    pub verified: Vec<VerifiedFile>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Expectations {
    pub spoken_words: Vec<String>,
    pub language: String,
    pub reference_text: String,
    pub speech_sample_rate: NonZeroU32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedFile {
    pub path: PathBuf,
    pub sha256: String,
}

#[derive(Debug)]
#[non_exhaustive]
pub enum FixtureFailure {
    Missing {
        path: PathBuf,
    },
    Unreadable {
        path: PathBuf,
        source: io::Error,
    },
    InvalidLine {
        path: PathBuf,
        line: usize,
        reason: &'static str,
    },
    ChecksumNotListed {
        path: PathBuf,
    },
    ChecksumMismatch {
        path: PathBuf,
        expected: String,
        actual: String,
    },
    InvalidExpectation {
        key: &'static str,
        reason: &'static str,
    },
    UnusableRecording {
        path: PathBuf,
        source: WaveFailure,
    },
}

impl fmt::Display for FixtureFailure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Missing { path } => {
                write!(formatter, "the fixture has no {}", path.display())
            }
            Self::Unreadable { path, source } => {
                write!(formatter, "{} could not be read: {source}", path.display())
            }
            Self::InvalidLine { path, line, reason } => {
                write!(formatter, "{} line {line} {reason}", path.display())
            }
            Self::ChecksumNotListed { path } => {
                write!(formatter, "{CHECKSUMS} does not list {}", path.display())
            }
            Self::ChecksumMismatch {
                path,
                expected,
                actual,
            } => write!(
                formatter,
                "{} has SHA-256 {actual}, approved {expected}",
                path.display()
            ),
            Self::InvalidExpectation { key, reason } => {
                write!(formatter, "{EXPECTATIONS} key {key} {reason}")
            }
            Self::UnusableRecording { path, source } => {
                write!(formatter, "{} is unusable: {source}", path.display())
            }
        }
    }
}

impl Error for FixtureFailure {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Unreadable { source, .. } => Some(source),
            Self::UnusableRecording { source, .. } => Some(source),
            Self::Missing { .. }
            | Self::InvalidLine { .. }
            | Self::ChecksumNotListed { .. }
            | Self::ChecksumMismatch { .. }
            | Self::InvalidExpectation { .. } => None,
        }
    }
}

impl Fixture {
    pub fn open(directory: &Path) -> Result<Self, FixtureFailure> {
        let checksums = parse_checksums(&read_text(directory, CHECKSUMS)?)?;
        let runtime_library = Path::new(RUNTIME_DIRECTORY).join(runtime_library_name());
        for path in required_files(directory, &runtime_library)? {
            if !checksums.contains_key(&path) {
                return Err(FixtureFailure::ChecksumNotListed { path });
            }
        }
        let verified = checksums
            .into_iter()
            .map(|(path, expected)| verify(directory, path, expected))
            .collect::<Result<Vec<_>, _>>()?;

        let expected = parse_expectations(&read_text(directory, EXPECTATIONS)?)?;
        let bytes = fs::read(directory.join(RECORDING))
            .map_err(|error| failed(Path::new(RECORDING), error))?;
        let recording =
            wave::parse(&bytes).map_err(|source| FixtureFailure::UnusableRecording {
                path: RECORDING.into(),
                source,
            })?;
        Ok(Self {
            runtime_library: directory.join(runtime_library),
            recognizer: RecognizerFiles::in_directory(&directory.join(RECOGNIZER_DIRECTORY)),
            synthesizer: SynthesizerFiles::in_directory(&directory.join(SYNTHESIZER_DIRECTORY)),
            recording,
            expected,
            verified,
        })
    }
}

pub fn spoken_words(text: &str) -> Vec<String> {
    text.replace('’', "'")
        .split(|c: char| !c.is_alphanumeric() && c != '\'')
        .map(|word| word.trim_matches('\'').to_lowercase())
        .filter(|word| !word.is_empty())
        .collect()
}

fn runtime_library_name() -> String {
    format!(
        "{}sherpa-onnx-c-api{}",
        env::consts::DLL_PREFIX,
        env::consts::DLL_SUFFIX
    )
}

fn required_files(
    directory: &Path,
    runtime_library: &Path,
) -> Result<Vec<PathBuf>, FixtureFailure> {
    let recognizer = RecognizerFiles::in_directory(Path::new(RECOGNIZER_DIRECTORY));
    let synthesizer = SynthesizerFiles::in_directory(Path::new(SYNTHESIZER_DIRECTORY));
    let mut required: Vec<PathBuf> = vec![
        EXPECTATIONS.into(),
        RECORDING.into(),
        runtime_library.to_owned(),
        recognizer.encoder,
        recognizer.decoder,
        recognizer.joiner,
        recognizer.tokens,
        synthesizer.model,
        synthesizer.voices,
        synthesizer.tokens,
        synthesizer.lexicon,
    ];
    let unreadable = |error| failed(Path::new(RUNTIME_DIRECTORY), error);
    for entry in fs::read_dir(directory.join(RUNTIME_DIRECTORY)).map_err(unreadable)? {
        let name = entry.map_err(unreadable)?.file_name();
        required.push(Path::new(RUNTIME_DIRECTORY).join(name));
    }
    Ok(required)
}

fn verify(
    directory: &Path,
    path: PathBuf,
    expected: String,
) -> Result<VerifiedFile, FixtureFailure> {
    let actual = File::open(directory.join(&path))
        .and_then(hex_digest)
        .map_err(|error| failed(&path, error))?;
    if actual != expected {
        return Err(FixtureFailure::ChecksumMismatch {
            path,
            expected,
            actual,
        });
    }
    Ok(VerifiedFile {
        path,
        sha256: actual,
    })
}

fn parse_checksums(contents: &str) -> Result<BTreeMap<PathBuf, String>, FixtureFailure> {
    let mut checksums = BTreeMap::new();
    for (index, line) in contents.lines().enumerate() {
        let invalid = |reason| invalid_line(CHECKSUMS, index, reason);
        let (digest, path) = line
            .split_once(' ')
            .and_then(|(digest, rest)| Some((digest, rest.strip_prefix([' ', '*'])?)))
            .ok_or_else(|| invalid("is not in sha256sum format"))?;
        if digest.len() != 64 || !digest.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            return Err(invalid("does not start with a SHA-256 digest"));
        }
        let path = path_inside(path).ok_or_else(|| invalid("names a path outside the fixture"))?;
        if checksums
            .insert(path, digest.to_ascii_lowercase())
            .is_some()
        {
            return Err(invalid("repeats a path"));
        }
    }
    Ok(checksums)
}

fn invalid_line(file: &str, index: usize, reason: &'static str) -> FixtureFailure {
    FixtureFailure::InvalidLine {
        path: file.into(),
        line: index + 1,
        reason,
    }
}

fn path_inside(path: &str) -> Option<PathBuf> {
    let mut inside = PathBuf::new();
    for component in Path::new(path).components() {
        match component {
            Component::Normal(name) => inside.push(name),
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    (!inside.as_os_str().is_empty()).then_some(inside)
}

fn parse_expectations(contents: &str) -> Result<Expectations, FixtureFailure> {
    let invalid = |key, reason| FixtureFailure::InvalidExpectation { key, reason };
    let mut values = BTreeMap::new();
    for (index, line) in contents.lines().enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        let invalid = |reason| invalid_line(EXPECTATIONS, index, reason);
        let (key, value) = line
            .split_once('=')
            .ok_or_else(|| invalid("has no value"))?;
        let key = key.trim();
        if ![SPOKEN_WORDS, LANGUAGE, REFERENCE_TEXT, SPEECH_SAMPLE_RATE].contains(&key) {
            return Err(invalid("is not a known expectation"));
        }
        if values.insert(key, value.trim()).is_some() {
            return Err(invalid("repeats a key"));
        }
    }
    let required = |key: &'static str| {
        values
            .get(key)
            .copied()
            .filter(|value| !value.is_empty())
            .ok_or_else(|| invalid(key, "is missing or empty"))
    };
    let spoken_words = spoken_words(required(SPOKEN_WORDS)?);
    if spoken_words.is_empty() {
        return Err(invalid(SPOKEN_WORDS, "contains no words"));
    }
    Ok(Expectations {
        spoken_words,
        language: required(LANGUAGE)?.to_owned(),
        reference_text: required(REFERENCE_TEXT)?.to_owned(),
        speech_sample_rate: required(SPEECH_SAMPLE_RATE)?
            .parse()
            .map_err(|_| invalid(SPEECH_SAMPLE_RATE, "is not a positive whole number"))?,
    })
}

fn read_text(directory: &Path, file: &str) -> Result<String, FixtureFailure> {
    fs::read_to_string(directory.join(file)).map_err(|error| failed(Path::new(file), error))
}

fn failed(path: &Path, source: io::Error) -> FixtureFailure {
    let path = path.to_owned();
    if source.kind() == ErrorKind::NotFound {
        FixtureFailure::Missing { path }
    } else {
        FixtureFailure::Unreadable { path, source }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scripted_runtime::ModelDirectory;

    const EXPECTED: &str = "spoken_words = Ask NOT what, your country’s plan!\n\
         language = en\n\
         reference_text = Two-thirds = most.\n\
         speech_sample_rate = 24000\n";

    const RECORDED: &[u8] = b"RIFF\0\0\0\0WAVE\
        fmt \x10\0\0\0\x01\0\x01\0\x80\x3e\0\0\0\x7d\0\0\x02\0\x10\0\
        data\x02\0\0\0\0\x40";

    fn fixture() -> ModelDirectory {
        let directory = ModelDirectory::empty();
        directory.write("expected.txt", EXPECTED.as_bytes());
        directory.write("recording.wav", RECORDED);
        directory.write(&format!("runtime/{}", runtime_library_name()), b"runtime");
        for name in [
            "runtime/companion",
            "parakeet/encoder.int8.onnx",
            "parakeet/decoder.int8.onnx",
            "parakeet/joiner.int8.onnx",
            "parakeet/tokens.txt",
            "kokoro/model.onnx",
            "kokoro/voices.bin",
            "kokoro/tokens.txt",
            "kokoro/lexicon-en-us.txt",
        ] {
            directory.write(name, name.as_bytes());
        }
        approve(&directory);
        directory
    }

    fn approve(directory: &ModelDirectory) {
        let runtime = Path::new(RUNTIME_DIRECTORY).join(runtime_library_name());
        let mut paths = required_files(directory.path(), &runtime).unwrap();
        paths.sort();
        paths.dedup();
        let lines: String = paths
            .iter()
            .map(|path| {
                let file = File::open(directory.path().join(path)).unwrap();
                format!("{}  ./{}\n", hex_digest(file).unwrap(), path.display())
            })
            .collect();
        directory.write(CHECKSUMS, lines.as_bytes());
    }

    fn failure(directory: &ModelDirectory) -> FixtureFailure {
        Fixture::open(directory.path()).unwrap_err()
    }

    #[test]
    fn an_approved_fixture_opens_with_every_file_verified() {
        let directory = fixture();
        let fixture = Fixture::open(directory.path()).unwrap();

        assert_eq!(fixture.verified.len(), 12);
        assert_eq!(fixture.recording.samples, [0.5]);
        assert_eq!(fixture.recording.sample_rate, 16_000);
        assert_eq!(
            fixture.expected.spoken_words,
            ["ask", "not", "what", "your", "country's", "plan"]
        );
        assert_eq!(fixture.expected.reference_text, "Two-thirds = most.");
        assert_eq!(fixture.expected.speech_sample_rate.get(), 24_000);
        assert!(fixture.runtime_library.is_file());
    }

    #[test]
    fn a_changed_file_is_named_with_both_digests() {
        let directory = fixture();
        directory.write("kokoro/voices.bin", b"abc");
        assert!(matches!(
            failure(&directory),
            FixtureFailure::ChecksumMismatch { path, actual, .. }
                if path == Path::new("kokoro").join("voices.bin")
                    && actual.starts_with("ba7816bf8f01cfea")
        ));
    }

    #[test]
    fn a_missing_model_is_named() {
        let directory = fixture();
        directory.remove("parakeet/joiner.int8.onnx");
        assert!(matches!(
            failure(&directory),
            FixtureFailure::Missing { path }
                if path == Path::new("parakeet").join("joiner.int8.onnx")
        ));
    }

    #[test]
    fn a_library_beside_the_runtime_needs_approval() {
        let directory = fixture();
        directory.write("runtime/unapproved", b"library");
        assert!(matches!(
            failure(&directory),
            FixtureFailure::ChecksumNotListed { path } if path.ends_with("unapproved")
        ));
    }

    #[test]
    fn checksum_lines_that_cannot_prove_a_file_are_refused() {
        let digest = "0".repeat(64);
        for (contents, line) in [
            (format!("{digest}  a\n{digest}  ../a\n"), 2),
            (format!("{digest}  /a\n"), 1),
            (format!("{digest}  .\n"), 1),
            (format!("{digest}  a\n{digest} *./a\n"), 2),
            (format!("{digest}\n"), 1),
            (format!("{}g  a\n", "0".repeat(63)), 1),
            (format!("{}  a\n", "0".repeat(63)), 1),
        ] {
            let failure = parse_checksums(&contents).unwrap_err();
            assert!(
                matches!(
                    failure,
                    FixtureFailure::InvalidLine { line: at, .. } if at == line
                ),
                "{contents:?}"
            );
        }
    }

    #[test]
    fn incomplete_expectations_are_refused_by_key() {
        let without_language = EXPECTED.replace("language = en\n", "");
        for (contents, expected_key) in [
            (without_language, LANGUAGE),
            (EXPECTED.replace("= en", "="), LANGUAGE),
            (EXPECTED.replace("24000", "0"), SPEECH_SAMPLE_RATE),
            (EXPECTED.replace("24000", "fast"), SPEECH_SAMPLE_RATE),
        ] {
            let failure = parse_expectations(&contents).unwrap_err();
            assert!(
                matches!(
                    &failure,
                    FixtureFailure::InvalidExpectation { key, .. } if *key == expected_key
                ),
                "{contents:?} gave {failure:?}"
            );
        }
    }

    #[test]
    fn misplaced_expectation_text_is_located_without_being_repeated() {
        for line in ["private words", "private words = en", "language = private"] {
            let failure = parse_expectations(&format!("{EXPECTED}{line}\n")).unwrap_err();
            let message = failure.to_string();
            assert!(message.starts_with("expected.txt line 5 "), "{message}");
            assert!(!message.contains("private"), "{message}");
        }
    }
}
