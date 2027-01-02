use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::SystemTime;

use tinyasr::{Models, Options, Session, lid};
use viky_stt::{Failure, HintsSnapshot, LiveSttEngine, LiveTake, Pcm, SttEngine, Transcript, code};

use crate::catalog::Pack;
use crate::failure::{LANGUAGE_UNSUPPORTED, MODEL_MISSING, check_cancelled, load_failed};
use crate::files;
use crate::finished;
use crate::language::Choice;
use crate::live::{self, Backend, Recognizer};
use crate::provider::ModelProvider;

pub struct TinyAsr<Provider> {
    provider: Provider,
    packs: Vec<&'static Pack>,
    resident: Mutex<Resident>,
}

#[derive(Default)]
struct Resident {
    acoustic: Hot<ModelFile, Models>,
    detector: Option<Arc<lid::Model>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ModelFile {
    path: PathBuf,
    bytes: u64,
    modified: Option<SystemTime>,
}

struct Hot<Key, Value>(Option<(Key, Arc<Value>)>);

impl<Provider: ModelProvider> TinyAsr<Provider> {
    pub fn new(provider: Provider, packs: &[&'static Pack]) -> Result<Self, Failure> {
        if packs.is_empty() {
            return Err(Failure::new(
                code::MISSING_MODEL,
                "TinyASR needs at least one pack",
            ));
        }
        for (index, pack) in packs.iter().enumerate() {
            if packs[..index].iter().any(|earlier| earlier.id == pack.id) {
                return Err(Failure::new(
                    "stt-model-repeated",
                    format!("TinyASR received the {} pack twice", pack.id),
                ));
            }
        }
        Ok(Self {
            provider,
            packs: packs.to_vec(),
            resident: Mutex::default(),
        })
    }

    pub fn prepare(&self, pack: &'static Pack, detect: bool) -> Result<(), Failure> {
        if !self.packs.iter().any(|known| known.id == pack.id) {
            return Err(Failure::new(
                MODEL_MISSING,
                format!("The {} pack is not one this engine may use", pack.id),
            ));
        }
        let lease = self.provider.acquire(pack)?;
        self.acoustic(pack, lease.as_ref(), &|| false)?;
        if detect {
            self.detector_in(lease.as_ref(), &|| false)?;
        }
        Ok(())
    }

    pub fn unload(&self) {
        *self.resident() = Resident::default();
    }

    fn acoustic(
        &self,
        pack: &'static Pack,
        directory: &Path,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Arc<Models>, Failure> {
        let mut resident = self.resident();
        check_cancelled(cancelled)?;
        let file = ModelFile::read(directory.join(pack.model.file));
        if file.is_err() {
            resident.acoustic = Hot::default();
        }
        let file = file?;
        resident.acoustic.get_or_load(file, |file| {
            let vad = files::voice_activity(directory)?;
            check_cancelled(cancelled)?;
            files::models(&file.path, &vad)
        })
    }

    fn detector_in(
        &self,
        directory: &Path,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Arc<lid::Model>, Failure> {
        let mut resident = self.resident();
        check_cancelled(cancelled)?;
        if let Some(detector) = &resident.detector {
            return Ok(Arc::clone(detector));
        }
        let vad = files::voice_activity(directory)?;
        check_cancelled(cancelled)?;
        let detector = Arc::new(files::detector(directory, &vad)?);
        resident.detector = Some(Arc::clone(&detector));
        Ok(detector)
    }

    fn resident(&self) -> MutexGuard<'_, Resident> {
        self.resident.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl<Provider: ModelProvider> SttEngine for TinyAsr<Provider> {
    fn transcribe(
        &self,
        audio: Pcm<'_>,
        hints: HintsSnapshot,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure> {
        live::transcribe(self, &self.packs, audio, &hints, cancelled)
    }
}

impl<Provider: ModelProvider> LiveSttEngine for TinyAsr<Provider> {
    fn live(
        &self,
        take: &mut dyn LiveTake,
        hints: HintsSnapshot,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure> {
        live::live(self, &self.packs, take, &hints, cancelled)
    }
}

impl<Provider: ModelProvider> Backend for TinyAsr<Provider> {
    type Detector = Arc<lid::Model>;

    fn detector(
        &self,
        packs: &[&'static Pack],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Arc<lid::Model>, Failure> {
        let lease = self.provider.acquire(packs[0])?;
        self.detector_in(lease.as_ref(), cancelled)
    }

    fn finished(
        &self,
        choice: Choice,
        hints: &HintsSnapshot,
        pcm: &[f32],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure> {
        let lease = self.provider.acquire(choice.pack)?;
        let models = self.acoustic(choice.pack, lease.as_ref(), cancelled)?;
        let terms: Vec<&str> = hints.terms().iter().map(String::as_str).collect();
        finished::decode(
            &models,
            choice.language,
            hints.context(),
            &terms,
            pcm,
            cancelled,
        )
    }

    fn recognize(
        &self,
        choice: Choice,
        hints: &HintsSnapshot,
        cancelled: &dyn Fn() -> bool,
        run: &mut dyn FnMut(&mut dyn Recognizer) -> Result<Transcript, Failure>,
    ) -> Result<Transcript, Failure> {
        let lease = self.provider.acquire(choice.pack)?;
        let models = self.acoustic(choice.pack, lease.as_ref(), cancelled)?;
        let mut session = Session::new(&models, choice.language, Options::default())
            .map_err(|detail| Failure::new(LANGUAGE_UNSUPPORTED, detail))?;
        live::bias(&mut session, hints);
        run(&mut session)
    }
}

impl ModelFile {
    fn read(path: PathBuf) -> Result<Self, Failure> {
        let metadata = path.metadata().map_err(|error| {
            if error.kind() == std::io::ErrorKind::NotFound {
                Failure::new(MODEL_MISSING, format!("TinyASR needs {}", path.display()))
            } else {
                load_failed(&path, error)
            }
        })?;
        Ok(Self {
            bytes: metadata.len(),
            modified: metadata.modified().ok(),
            path,
        })
    }
}

impl<Key, Value> Default for Hot<Key, Value> {
    fn default() -> Self {
        Self(None)
    }
}

impl<Key: PartialEq, Value> Hot<Key, Value> {
    fn get_or_load<Failure>(
        &mut self,
        key: Key,
        load: impl FnOnce(&Key) -> Result<Value, Failure>,
    ) -> Result<Arc<Value>, Failure> {
        if let Some((held, value)) = &self.0
            && *held == key
        {
            return Ok(Arc::clone(value));
        }
        self.0 = None;
        let value = Arc::new(load(&key)?);
        self.0 = Some((key, Arc::clone(&value)));
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_model_stays_hot_and_the_idle_one_is_released_before_the_next_loads() {
        let mut hot = Hot::default();
        let first = hot.get_or_load("a", |_| Ok::<_, ()>(1)).unwrap();
        let weak = Arc::downgrade(&first);
        drop(first);
        assert_eq!(*hot.get_or_load("a", |_| Err(())).unwrap(), 1);
        let second = hot.get_or_load("b", |_| {
            assert!(weak.upgrade().is_none());
            Ok::<_, ()>(2)
        });
        assert_eq!(*second.unwrap(), 2);
        hot.get_or_load("c", |_| Err(())).unwrap_err();
        assert_eq!(*hot.get_or_load("b", |_| Ok::<_, ()>(3)).unwrap(), 3);
    }
}
