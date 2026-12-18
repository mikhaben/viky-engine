use std::path::{Path, PathBuf};
use std::{env, fs, process};

use viky_local::{Fixture, FixtureFailure, LocalFailure, Runtime, spoken_words};

struct TemporaryDirectory {
    path: PathBuf,
}

impl TemporaryDirectory {
    fn new(test: &str) -> Self {
        let path = env::temp_dir().join(format!("viky-local-public-{test}-{}", process::id()));
        fs::create_dir(&path).expect("the temporary directory name is unused");
        Self { path }
    }
}

impl Drop for TemporaryDirectory {
    fn drop(&mut self) {
        if let Err(error) = fs::remove_dir_all(&self.path) {
            eprintln!("could not remove {}: {error}", self.path.display());
        }
    }
}

#[test]
fn an_unprovisioned_fixture_fails_by_the_name_of_its_checksum_file() {
    let directory = TemporaryDirectory::new("unprovisioned");
    for fixture in [directory.path.clone(), directory.path.join("absent")] {
        let failure = Fixture::open(&fixture).unwrap_err();
        assert!(matches!(
            failure,
            FixtureFailure::Missing { path } if path == Path::new("SHA256SUMS")
        ));
    }
}

#[test]
fn a_missing_runtime_is_reported_before_anything_is_loaded() {
    let directory = TemporaryDirectory::new("missing-runtime");
    let library = directory.path.join("libsherpa-onnx-c-api");
    assert!(matches!(
        Runtime::load(&library).unwrap_err(),
        LocalFailure::AssetMissing { path, .. } if path == library
    ));
    assert!(matches!(
        Runtime::load(&directory.path).unwrap_err(),
        LocalFailure::AssetPathUnsupported { path, .. } if path == directory.path
    ));
}

#[test]
fn a_file_that_is_not_a_library_fails_the_same_way_on_every_attempt() {
    let directory = TemporaryDirectory::new("invalid-runtime");
    let library = directory.path.join("libsherpa-onnx-c-api");
    fs::write(&library, b"not a library").unwrap();
    for _ in 0..2 {
        let failure = Runtime::load(&library).unwrap_err();
        assert_eq!(failure.code(), "local-runtime-not-loaded");
        let message = failure.to_string();
        assert!(message.contains("libsherpa-onnx-c-api"));
        assert!(!message.contains("invalid-runtime"));
    }
}

#[test]
fn word_comparison_ignores_case_and_punctuation_but_not_words() {
    let expected = ["don't", "stop", "at", "the", "well", "known", "7"];
    assert_eq!(spoken_words("Don’t stop, at “the” WELL-known 7!"), expected);
    assert_ne!(spoken_words("Don't stop at the known 7"), expected);
}
