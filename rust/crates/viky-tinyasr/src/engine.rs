use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use tinyasr::{Models, Options, Session, lid};
use viky_stt::{Failure, HintsSnapshot, LiveSttEngine, LiveTake, Pcm, SttEngine, Transcript, code};

use crate::catalog::Pack;
use crate::failure::{LANGUAGE_UNSUPPORTED, MODEL_MISSING, check_cancelled, load_failed};
use crate::files::{self, FileStamp};
use crate::finished::{self, Detector};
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
    stamp: FileStamp,
}

struct Hot<Key, Value>(Option<(Key, Arc<Value>)>);

pub(crate) struct Detecting<Lease> {
    model: Arc<lid::Model>,
    _lease: Lease,
}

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

    fn hand_over(
        &self,
        detecting: Option<Detecting<Provider::Lease>>,
        pack: &'static Pack,
    ) -> Result<Provider::Lease, Failure> {
        let lease = self.provider.acquire(pack)?;
        drop(detecting);
        Ok(lease)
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
    type Detector = Detecting<Provider::Lease>;

    fn detector(
        &self,
        packs: &[&'static Pack],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Self::Detector, Failure> {
        let lease = self.provider.acquire(packs[0])?;
        let model = self.detector_in(lease.as_ref(), cancelled)?;
        Ok(Detecting {
            model,
            _lease: lease,
        })
    }

    fn finished(
        &self,
        choice: Choice,
        detecting: Option<Self::Detector>,
        hints: &HintsSnapshot,
        pcm: &[f32],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure> {
        let lease = self.hand_over(detecting, choice.pack)?;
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
        detecting: Option<Self::Detector>,
        hints: &HintsSnapshot,
        cancelled: &dyn Fn() -> bool,
        run: &mut dyn FnMut(&mut dyn Recognizer) -> Result<Transcript, Failure>,
    ) -> Result<Transcript, Failure> {
        let lease = self.hand_over(detecting, choice.pack)?;
        let models = self.acoustic(choice.pack, lease.as_ref(), cancelled)?;
        let mut session = Session::new(&models, choice.language, Options::default())
            .map_err(|detail| Failure::new(LANGUAGE_UNSUPPORTED, detail))?;
        live::bias(&mut session, hints);
        run(&mut session)
    }
}

impl<Lease> Detector for Detecting<Lease> {
    fn speech_in(&self, pcm: &[f32]) -> Vec<(usize, usize)> {
        self.model.speech_in(pcm)
    }

    fn language(&self, pcm: &[f32], candidates: &[&str]) -> Option<String> {
        self.model.language(pcm, candidates)
    }
}

impl ModelFile {
    fn read(path: PathBuf) -> Result<Self, Failure> {
        let stamp = FileStamp::read(&path).map_err(|error| {
            if error.kind() == std::io::ErrorKind::NotFound {
                Failure::new(MODEL_MISSING, format!("TinyASR needs {}", path.display()))
            } else {
                load_failed(&path, error)
            }
        })?;
        Ok(Self { path, stamp })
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
pub(crate) mod tests {
    use std::cell::{Cell, RefCell};

    use viky_stt::Hints;

    use super::*;
    use crate::catalog::pack;

    fn tiny_detector(language: &str) -> lid::Model {
        const WIDTH: u32 = 4;
        fn tensor(file: &mut Vec<u8>, rows: u32, columns: u32) {
            file.push(0);
            file.extend([rows, columns].map(u32::to_le_bytes).concat());
            file.resize(file.len() + (rows * columns * 4) as usize, 0);
        }
        let mut file = b"TLID".to_vec();
        file.extend([1, 1, WIDTH, 1, 0, 1].map(u32::to_le_bytes).concat());
        file.push(language.len() as u8);
        file.extend(language.as_bytes());
        file.resize(file.len() + 201 * 4, 0);
        for (rows, columns) in [
            (WIDTH, 3),
            (WIDTH, 1),
            (WIDTH, 3 * WIDTH),
            (WIDTH, 1),
            (WIDTH, 1),
            (WIDTH, 1),
            (1, WIDTH),
            (1, 1),
            (WIDTH, 1),
            (WIDTH, 1),
            (1, WIDTH),
            (1, 1),
        ] {
            tensor(&mut file, rows, columns);
        }
        lid::Model::from_bytes(&file).expect("a well formed detector")
    }

    pub(crate) fn detecting<Provider: ModelProvider>(
        provider: Provider,
        packs: &[&'static Pack],
        language: &str,
    ) -> TinyAsr<Provider> {
        let engine = TinyAsr::new(provider, packs).expect("usable packs");
        engine.resident().detector = Some(Arc::new(tiny_detector(language)));
        engine
    }

    #[derive(Default)]
    struct Ledger {
        log: RefCell<Vec<String>>,
        absent: Cell<Option<&'static str>>,
    }

    struct Entry<'a> {
        ledger: &'a Ledger,
        pack: &'static str,
    }

    impl<'a> ModelProvider for &'a Ledger {
        type Lease = Entry<'a>;

        fn acquire(&self, pack: &'static Pack) -> Result<Entry<'a>, Failure> {
            if self.absent.get() == Some(pack.id) {
                return Err(Failure::new(MODEL_MISSING, pack.id));
            }
            self.log.borrow_mut().push(format!("hold {}", pack.id));
            Ok(Entry {
                ledger: self,
                pack: pack.id,
            })
        }
    }

    impl AsRef<Path> for Entry<'_> {
        fn as_ref(&self) -> &Path {
            Path::new("/nonexistent/tinyasr")
        }
    }

    impl Drop for Entry<'_> {
        fn drop(&mut self) {
            self.ledger
                .log
                .borrow_mut()
                .push(format!("release {}", self.pack));
        }
    }

    fn automatic() -> HintsSnapshot {
        HintsSnapshot::freeze(&Hints::default())
    }

    #[test]
    fn the_detector_pack_is_held_until_the_chosen_pack_is() {
        let packs = ["fr-de", "en-ru-uk"].map(|id| pack(id).expect("a catalogue pack"));
        let pcm = Pcm {
            mono: &[0.0; 1_600],
            rate_hz: 16_000,
        };
        let handed_over = [
            "hold fr-de",
            "hold en-ru-uk",
            "release fr-de",
            "release en-ru-uk",
        ];

        let finished = Ledger::default();
        detecting(&finished, &packs, "en")
            .transcribe(pcm, automatic(), &|| false)
            .expect_err("there is no speech model");
        assert_eq!(*finished.log.borrow(), handed_over);

        let live = Ledger::default();
        let engine = detecting(&live, &packs, "en");
        let choice = Choice {
            pack: packs[1],
            language: "en",
        };
        let detector = engine.detector(&packs, &|| false).expect("a detector");
        engine
            .recognize(choice, Some(detector), &automatic(), &|| false, &mut |_| {
                panic!("there is no speech model")
            })
            .expect_err("there is no speech model");
        assert_eq!(*live.log.borrow(), handed_over);

        let gone = Ledger::default();
        gone.absent.set(Some("en-ru-uk"));
        let failure = detecting(&gone, &packs, "en")
            .transcribe(pcm, automatic(), &|| false)
            .expect_err("the chosen pack is gone");
        assert_eq!(failure.code, MODEL_MISSING);
        assert_eq!(*gone.log.borrow(), ["hold fr-de", "release fr-de"]);
    }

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
