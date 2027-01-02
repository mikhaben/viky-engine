#![forbid(unsafe_code)]

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};

use viky_stt::{Failure, Hints, HintsSnapshot, Pcm, SttEngine, code};
use viky_tinyasr::{Directory, ModelProvider, Pack, TinyAsr, catalog, pack};

static FOLDERS: AtomicU32 = AtomicU32::new(0);

struct Folder(PathBuf);

impl Folder {
    fn new() -> Self {
        let name = format!(
            "viky-tinyasr-{}-{}",
            std::process::id(),
            FOLDERS.fetch_add(1, Ordering::Relaxed)
        );
        let path = std::env::temp_dir().join(name);
        fs::create_dir(&path).expect("the test folder is new");
        Self(path)
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Unreachable;

impl ModelProvider for Unreachable {
    type Lease = PathBuf;

    fn acquire(&self, pack: &'static Pack) -> Result<PathBuf, Failure> {
        panic!("the {} pack was not needed", pack.id)
    }
}

fn english() -> &'static Pack {
    pack("en-ru-uk").expect("the catalogue lists English")
}

fn hints() -> HintsSnapshot {
    HintsSnapshot::freeze(&Hints {
        language: Some("en".to_owned()),
        ..Hints::default()
    })
}

fn transcribe<Provider: ModelProvider>(provider: Provider, mono: &[f32], rate_hz: u32) -> Failure {
    TinyAsr::new(provider, &[english()])
        .expect("one pack is enough")
        .transcribe(Pcm { mono, rate_hz }, hints(), &|| false)
        .expect_err("these takes cannot decode")
}

#[test]
fn a_damaged_file_is_named() {
    let folder = Folder::new();
    for artifact in english().artifacts() {
        fs::write(folder.0.join(artifact.file), b"not gzip").unwrap();
    }
    let failure = transcribe(Directory::new(english(), &folder.0), &[0.0; 160], 16_000);
    assert_eq!(failure.code, "stt-model-load-failed");
    assert!(failure.message.contains("silero_vad.onnx.gz"), "{failure}");
}

#[test]
fn a_missing_file_is_named() {
    let folder = Folder::new();
    let failure = transcribe(Directory::new(english(), &folder.0), &[0.0; 160], 16_000);
    assert_eq!(failure.code, "stt-model-missing");
    assert!(failure.message.contains("en-ru-uk.tzf.gz"), "{failure}");
}

#[test]
fn unusable_audio_is_rejected_before_any_pack_is_opened() {
    let failure = transcribe(Unreachable, &[0.0; 160], 44_100);
    assert_eq!(failure.code, code::SAMPLE_RATE_MISMATCH);
    let failure = transcribe(Unreachable, &[0.0, f32::NEG_INFINITY], 16_000);
    assert_eq!(failure.code, "stt-audio-not-finite");
}

#[test]
fn an_engine_rejects_an_empty_or_repeated_pack_list() {
    let refused = |packs: &[&'static Pack]| TinyAsr::new(Unreachable, packs).err().unwrap();
    assert_eq!(refused(&[]).code, code::MISSING_MODEL);
    assert_eq!(refused(&[english(), english()]).code, "stt-model-repeated");
}

#[test]
fn a_directory_serves_only_its_own_pack() {
    let other = &catalog()[1];
    let directory = Directory::new(english(), Path::new("/nonexistent"));
    assert_eq!(
        directory.acquire(other).unwrap_err().code,
        "stt-model-missing"
    );
    let engine = TinyAsr::new(Unreachable, &[english()]).unwrap();
    assert_eq!(
        engine.prepare(other, true).unwrap_err().code,
        "stt-model-missing"
    );
}
