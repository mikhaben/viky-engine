mod error;
mod transfer;

use std::collections::BTreeMap;
use std::fs::{self, File, TryLockError};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::thread::sleep;
use std::time::Duration;

use viky_models::{Claim, ModelKey, Operation, Residency};
use viky_stt::Failure;

pub use error::InstallError;

use crate::catalog::{Artifact, LANGUAGE_ID, Pack, VOICE_ACTIVITY, catalog};
use crate::files::FileStamp;
use crate::provider::ModelProvider;
use transfer::check_cancelled;

const FAMILY: &str = "tinyasr";
const LOCK_FILE: &str = ".lock";
const WORK_FOLDER: &str = ".incoming";
const LOCK_POLL: Duration = Duration::from_millis(20);

static OPEN_STORES: Mutex<BTreeMap<PathBuf, Weak<Inner>>> = Mutex::new(BTreeMap::new());

pub trait Fetch {
    fn get(
        &mut self,
        url: &str,
        expected_bytes: u64,
        into: &mut dyn Write,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<(), InstallError>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Absent,
    Installing,
    Damaged,
    Unverified,
    Verified,
}

#[derive(Debug, Clone)]
pub struct PackStore {
    inner: Arc<Inner>,
}

#[derive(Debug)]
pub struct PackLease {
    directory: PathBuf,
    _use: Held,
}

#[derive(Debug)]
struct Inner {
    root: PathBuf,
    manifest: Manifest,
    disk: Disk,
    state: Mutex<State>,
}

#[derive(Debug, Clone, Copy)]
struct Manifest {
    packs: &'static [Pack],
    shared: [&'static Artifact; 2],
}

#[derive(Debug, Clone, Copy)]
struct Disk {
    link: fn(&Path, &Path) -> io::Result<()>,
    write: fn(&mut File, &[u8]) -> io::Result<()>,
    sync_folder: fn(&Path) -> io::Result<()>,
}

#[derive(Debug, Default)]
struct State {
    residency: Residency,
    installing: Option<&'static str>,
    verified: BTreeMap<&'static str, [FileStamp; 3]>,
}

#[derive(Debug)]
struct Held {
    store: Arc<Inner>,
    claim: Claim,
}

impl PackStore {
    pub fn open(root: impl AsRef<Path>) -> Result<Self, InstallError> {
        let manifest = Manifest {
            packs: catalog(),
            shared: [VOICE_ACTIVITY, LANGUAGE_ID],
        };
        let disk = Disk {
            link: |source, destination| fs::hard_link(source, destination),
            write: transfer::write_all,
            sync_folder: transfer::sync_folder,
        };
        Self::open_with(root.as_ref(), manifest, disk)
    }

    fn open_with(root: &Path, manifest: Manifest, disk: Disk) -> Result<Self, InstallError> {
        let root = ModelKey::resolve(FAMILY, "root", root)?.root().to_owned();
        let mut stores = OPEN_STORES.lock().unwrap_or_else(PoisonError::into_inner);
        stores.retain(|_, store| store.strong_count() > 0);
        if let Some(inner) = stores.get(&root).and_then(Weak::upgrade) {
            return Ok(Self { inner });
        }
        let inner = Arc::new(Inner {
            root: root.clone(),
            manifest,
            disk,
            state: Mutex::default(),
        });
        stores.insert(root, Arc::downgrade(&inner));
        Ok(Self { inner })
    }

    pub fn status(&self, id: &str) -> Result<Status, InstallError> {
        let store = &self.inner;
        let pack = store.pack(id)?;
        if store.state().installing == Some(pack.id) {
            return Ok(Status::Installing);
        }
        if !store.has_folder(pack)? {
            return Ok(Status::Absent);
        }
        match store.stamps(pack) {
            Ok(stamps) if store.state().verified.get(pack.id) == Some(&stamps) => {
                Ok(Status::Verified)
            }
            Ok(_) => Ok(Status::Unverified),
            Err(error) if error.is_damage() => Ok(Status::Damaged),
            Err(error) => Err(error),
        }
    }

    pub fn verify(&self, id: &str) -> Result<(), InstallError> {
        let pack = self.inner.pack(id)?;
        let _reading = Inner::hold(&self.inner, Operation::Lease, pack)?;
        self.inner.state().verified.remove(pack.id);
        self.inner.require_verified(pack, &|| false)
    }

    pub fn install(
        &self,
        id: &str,
        fetch: &mut dyn Fetch,
        progress: &mut dyn FnMut(u64, u64),
        cancelled: &dyn Fn() -> bool,
    ) -> Result<(), InstallError> {
        let store = &self.inner;
        let pack = store.pack(id)?;
        check_cancelled(cancelled)?;
        let _changing = store.wait_for_changes(cancelled)?;
        store.recover()?;
        let artifacts = store.artifacts(pack);
        let total = artifacts.iter().map(|artifact| artifact.bytes).sum();
        match store.require_verified(pack, cancelled) {
            Ok(()) => {
                progress(total, total);
                return Ok(());
            }
            Err(error) if error.is_damage() => {}
            Err(error) => return Err(error),
        }
        let _installing = Installing::begin(store, pack)?;
        let staging = store.work(pack, "");
        let staged = store
            .stage(pack, &staging, fetch, progress, total, cancelled)
            .and_then(|()| check_cancelled(cancelled))
            .and_then(|()| store.publish(pack, &staging));
        if let Err(error) = staged {
            let _ = remove_folder(&staging);
            return Err(error);
        }
        progress(total, total);
        Ok(())
    }

    pub fn remove(&self, id: &str) -> Result<(), InstallError> {
        let store = &self.inner;
        let pack = store.pack(id)?;
        let root = &store.root;
        if !root.try_exists().map_err(InstallError::at(root))? {
            return Ok(());
        }
        let _changing = store
            .try_change()?
            .ok_or_else(|| InstallError::Busy { root: root.clone() })?;
        store.recover()?;
        if !store.has_folder(pack)? {
            return Ok(());
        }
        let _removing = Inner::hold(store, Operation::Remove, pack)?;
        store.state().verified.remove(pack.id);
        let work = root.join(WORK_FOLDER);
        fs::create_dir_all(&work).map_err(InstallError::at(&work))?;
        let (folder, removed) = (store.folder(pack), store.work(pack, ".removed"));
        if let Err(error) = fs::rename(&folder, &removed) {
            return if store.has_folder(pack)? {
                Err(InstallError::at(&folder)(error))
            } else {
                Ok(())
            };
        }
        store.sync(root)?;
        remove_folder(&removed)
    }
}

impl ModelProvider for PackStore {
    type Lease = PackLease;

    fn acquire(&self, pack: &'static Pack) -> Result<PackLease, Failure> {
        let held = Inner::hold(&self.inner, Operation::Lease, pack)?;
        self.inner.require_verified(pack, &|| false)?;
        Ok(PackLease {
            directory: self.inner.folder(pack),
            _use: held,
        })
    }
}

impl AsRef<Path> for PackLease {
    fn as_ref(&self) -> &Path {
        &self.directory
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn pack(&self, id: &str) -> Result<&'static Pack, InstallError> {
        self.manifest
            .packs
            .iter()
            .find(|pack| pack.id == id)
            .ok_or_else(|| InstallError::UnknownPack { id: id.to_owned() })
    }

    fn artifacts(&self, pack: &'static Pack) -> [&'static Artifact; 3] {
        let [voice_activity, language_id] = self.manifest.shared;
        [&pack.model, voice_activity, language_id]
    }

    fn folder(&self, pack: &Pack) -> PathBuf {
        self.root.join(pack.id)
    }

    fn work(&self, pack: &Pack, suffix: &str) -> PathBuf {
        self.root
            .join(WORK_FOLDER)
            .join(format!("{}{suffix}", pack.id))
    }

    fn has_folder(&self, pack: &Pack) -> Result<bool, InstallError> {
        is_plain_folder(&self.folder(pack))
    }

    fn hold(
        store: &Arc<Self>,
        operation: Operation,
        pack: &'static Pack,
    ) -> Result<Held, InstallError> {
        let key = ModelKey::resolve(FAMILY, pack.id, &store.folder(pack))?;
        let grant = store
            .state()
            .residency
            .begin(operation, key)
            .map_err(|refusal| refusal.failure)?;
        Ok(Held {
            store: Arc::clone(store),
            claim: grant.claim,
        })
    }

    fn stamps(&self, pack: &'static Pack) -> Result<[FileStamp; 3], InstallError> {
        let folder = self.folder(pack);
        let stamp = |artifact: &'static Artifact| {
            let path = folder.join(artifact.file);
            transfer::require_size(artifact, &path)?;
            FileStamp::read(&path).map_err(InstallError::at(&path))
        };
        let [model, voice_activity, language_id] = self.artifacts(pack);
        Ok([stamp(model)?, stamp(voice_activity)?, stamp(language_id)?])
    }

    fn require_verified(
        &self,
        pack: &'static Pack,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<(), InstallError> {
        let folder = self.folder(pack);
        if !self.has_folder(pack)? {
            return Err(InstallError::Missing { path: folder });
        }
        let stamps = self.stamps(pack)?;
        if self.state().verified.get(pack.id) == Some(&stamps) {
            return Ok(());
        }
        for artifact in self.artifacts(pack) {
            transfer::verify(artifact, &folder.join(artifact.file), cancelled)?;
        }
        self.state().verified.insert(pack.id, stamps);
        Ok(())
    }

    fn try_change(&self) -> Result<Option<File>, InstallError> {
        fs::create_dir_all(&self.root).map_err(InstallError::at(&self.root))?;
        let path = self.root.join(LOCK_FILE);
        let file = File::options()
            .create(true)
            .truncate(false)
            .write(true)
            .open(&path)
            .map_err(InstallError::at(&path))?;
        match file.try_lock() {
            Ok(()) => Ok(Some(file)),
            Err(TryLockError::WouldBlock) => Ok(None),
            Err(TryLockError::Error(error)) => Err(InstallError::at(&path)(error)),
        }
    }

    fn wait_for_changes(&self, cancelled: &dyn Fn() -> bool) -> Result<File, InstallError> {
        loop {
            if let Some(lock) = self.try_change()? {
                return Ok(lock);
            }
            check_cancelled(cancelled)?;
            sleep(LOCK_POLL);
        }
    }

    fn recover(&self) -> Result<(), InstallError> {
        if !is_plain_folder(&self.root.join(WORK_FOLDER))? {
            return Ok(());
        }
        for pack in self.manifest.packs {
            let previous = self.work(pack, ".previous");
            if is_plain_folder(&previous)? && !self.has_folder(pack)? {
                let folder = self.folder(pack);
                fs::rename(&previous, &folder).map_err(InstallError::at(&folder))?;
            }
            for suffix in ["", ".previous", ".removed"] {
                remove_folder(&self.work(pack, suffix))?;
            }
        }
        Ok(())
    }

    fn stage(
        &self,
        pack: &'static Pack,
        staging: &Path,
        fetch: &mut dyn Fetch,
        progress: &mut dyn FnMut(u64, u64),
        total: u64,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<(), InstallError> {
        fs::create_dir_all(staging).map_err(InstallError::at(staging))?;
        let mut done = 0;
        let mut uncommitted = |count: u64| progress(count.min(total.saturating_sub(1)), total);
        for artifact in self.artifacts(pack) {
            check_cancelled(cancelled)?;
            let destination = staging.join(artifact.file);
            if !self.reuse(pack, artifact, &destination, cancelled)? {
                let mut received = |count: u64| uncommitted(done + count);
                transfer::download(
                    self.disk,
                    artifact,
                    &destination,
                    fetch,
                    &mut received,
                    cancelled,
                )?;
            }
            done += artifact.bytes;
            uncommitted(done);
        }
        self.sync(staging)
    }

    fn sync(&self, folder: &Path) -> Result<(), InstallError> {
        (self.disk.sync_folder)(folder).map_err(InstallError::at(folder))
    }

    fn reuse(
        &self,
        pack: &'static Pack,
        artifact: &'static Artifact,
        destination: &Path,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<bool, InstallError> {
        for owner in self.manifest.packs {
            let holds_it = owner.id == pack.id || artifact != &pack.model;
            if !holds_it
                || matches!(
                    self.has_folder(owner),
                    Ok(false) | Err(InstallError::NotAPackFolder { .. })
                )
            {
                continue;
            }
            let source = self.folder(owner).join(artifact.file);
            if transfer::reuse(self.disk, artifact, &source, destination, cancelled)? {
                return Ok(true);
            }
        }
        Ok(false)
    }

    fn publish(&self, pack: &'static Pack, staging: &Path) -> Result<(), InstallError> {
        let (folder, previous) = (self.folder(pack), self.work(pack, ".previous"));
        let replaces = self.has_folder(pack)?;
        if replaces {
            fs::rename(&folder, &previous).map_err(InstallError::at(&folder))?;
        }
        let published = fs::rename(staging, &folder)
            .map_err(InstallError::at(&folder))
            .and_then(|()| {
                let stamps = self.stamps(pack)?;
                self.sync(&self.root)?;
                Ok(stamps)
            });
        match published {
            Ok(stamps) => {
                self.state().verified.insert(pack.id, stamps);
                let _ = remove_folder(&previous);
                Ok(())
            }
            Err(error) => {
                self.take_back(pack, staging, replaces)
                    .map_err(|failed| InstallError::not_undone(&folder, &error, &failed))?;
                Err(error)
            }
        }
    }

    fn take_back(&self, pack: &Pack, staging: &Path, replaces: bool) -> io::Result<()> {
        let folder = self.folder(pack);
        if folder.try_exists()? {
            fs::rename(&folder, staging)?;
        }
        if replaces {
            fs::rename(self.work(pack, ".previous"), &folder)?;
        }
        Ok(())
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        let finished = self.store.state().residency.finish(self.claim);
        debug_assert!(finished.is_ok(), "a held claim finishes once");
    }
}

struct Installing<'a> {
    store: &'a Inner,
    _claim: Held,
}

impl<'a> Installing<'a> {
    fn begin(store: &'a Arc<Inner>, pack: &'static Pack) -> Result<Self, InstallError> {
        let claim = Inner::hold(store, Operation::Install, pack)?;
        store.state().installing = Some(pack.id);
        Ok(Self {
            store,
            _claim: claim,
        })
    }
}

impl Drop for Installing<'_> {
    fn drop(&mut self) {
        self.store.state().installing = None;
    }
}

fn is_plain_folder(path: &Path) -> Result<bool, InstallError> {
    match path.symlink_metadata() {
        Ok(metadata) if metadata.is_dir() => Ok(true),
        Ok(_) => Err(InstallError::NotAPackFolder {
            path: path.to_owned(),
        }),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(InstallError::at(path)(error)),
    }
}

fn remove_folder(path: &Path) -> Result<(), InstallError> {
    if is_plain_folder(path)? {
        fs::remove_dir_all(path).map_err(InstallError::at(path))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests;
