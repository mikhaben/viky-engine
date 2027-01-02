use std::fs::File;
use std::io::{self, Read};
use std::path::Path;
use std::thread::available_parallelism;
use std::time::SystemTime;

use flate2::read::GzDecoder;
use tinyasr::{Files, Models, lid};
use viky_stt::Failure;

use crate::catalog::{LANGUAGE_ID, VOICE_ACTIVITY};
use crate::failure::{MODEL_MISSING, load_failed};

const MAX_INFLATED_BYTES: u64 = 256 * 1024 * 1024;
const MAX_THREADS: usize = 4;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct FileStamp {
    bytes: u64,
    modified: Option<SystemTime>,
}

impl FileStamp {
    pub(crate) fn read(path: &Path) -> io::Result<Self> {
        let metadata = path.metadata()?;
        Ok(Self {
            bytes: metadata.len(),
            modified: metadata.modified().ok(),
        })
    }
}

pub(crate) fn voice_activity(directory: &Path) -> Result<Vec<u8>, Failure> {
    inflate(&directory.join(VOICE_ACTIVITY.file))
}

pub(crate) fn models(path: &Path, vad: &[u8]) -> Result<Models, Failure> {
    let mut models = Models::load(Files {
        asr: &inflate(path)?,
        vad,
    })
    .map_err(|detail| load_failed(path, detail))?;
    models.set_threads(threads());
    Ok(models)
}

pub(crate) fn detector(directory: &Path, vad: &[u8]) -> Result<lid::Model, Failure> {
    let path = directory.join(LANGUAGE_ID.file);
    let mut detector =
        lid::Model::from_bytes(&inflate(&path)?).map_err(|detail| load_failed(&path, detail))?;
    detector
        .set_vad(vad)
        .map_err(|detail| load_failed(&path, detail))?;
    detector.set_threads(threads());
    Ok(detector)
}

fn threads() -> usize {
    available_parallelism().map_or(1, |count| count.get().min(MAX_THREADS))
}

fn inflate(path: &Path) -> Result<Vec<u8>, Failure> {
    let mut bytes = Vec::new();
    File::open(path)
        .and_then(|file| {
            GzDecoder::new(file)
                .take(MAX_INFLATED_BYTES + 1)
                .read_to_end(&mut bytes)
        })
        .map_err(|error| {
            if error.kind() == io::ErrorKind::NotFound {
                Failure::new(MODEL_MISSING, format!("TinyASR needs {}", path.display()))
            } else {
                load_failed(path, error)
            }
        })?;
    if bytes.len() as u64 > MAX_INFLATED_BYTES {
        return Err(load_failed(
            path,
            format!(
                "unpacked size exceeds the {MAX_INFLATED_BYTES}-byte limit after {} bytes; reinstall the pack",
                bytes.len()
            ),
        ));
    }
    Ok(bytes)
}
