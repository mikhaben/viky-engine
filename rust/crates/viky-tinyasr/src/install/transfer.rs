use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::Path;

use sha2::{Digest, Sha256};

use super::error::InstallError;
use super::{Disk, Fetch};
use crate::catalog::Artifact;

const BLOCK: usize = 64 * 1024;

pub(super) fn check_cancelled(cancelled: &dyn Fn() -> bool) -> Result<(), InstallError> {
    if cancelled() {
        return Err(InstallError::Cancelled);
    }
    Ok(())
}

pub(super) fn download(
    disk: Disk,
    artifact: &'static Artifact,
    destination: &Path,
    fetch: &mut dyn Fetch,
    received: &mut dyn FnMut(u64),
    cancelled: &dyn Fn() -> bool,
) -> Result<(), InstallError> {
    let mut sink = Sink {
        disk,
        artifact,
        path: destination,
        file: File::create_new(destination).map_err(InstallError::at(destination))?,
        digest: Sha256::new(),
        count: 0,
        failure: None,
        received,
        cancelled,
    };
    let outcome = fetch.get(&artifact.url(), artifact.bytes, &mut sink, cancelled);
    if let Some(failure) = sink.failure {
        return Err(failure);
    }
    check_cancelled(cancelled)?;
    outcome?;
    if sink.count != artifact.bytes {
        return Err(wrong_size(artifact, sink.count));
    }
    require_digest(artifact, sink.digest)?;
    sink.file.sync_all().map_err(InstallError::at(destination))
}

struct Sink<'a> {
    disk: Disk,
    artifact: &'static Artifact,
    path: &'a Path,
    file: File,
    digest: Sha256,
    count: u64,
    failure: Option<InstallError>,
    received: &'a mut dyn FnMut(u64),
    cancelled: &'a dyn Fn() -> bool,
}

impl Sink<'_> {
    fn accept(&mut self, bytes: &[u8]) -> Result<(), InstallError> {
        check_cancelled(self.cancelled)?;
        let total = self.count + bytes.len() as u64;
        if total > self.artifact.bytes {
            return Err(wrong_size(self.artifact, total));
        }
        (self.disk.write)(&mut self.file, bytes).map_err(InstallError::at(self.path))?;
        self.digest.update(bytes);
        self.count = total;
        (self.received)(total);
        Ok(())
    }
}

impl Write for Sink<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if self.failure.is_none() {
            self.failure = self.accept(bytes).err();
        }
        match &self.failure {
            Some(failure) => Err(io::Error::other(failure.to_string())),
            None => Ok(bytes.len()),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub(super) fn reuse(
    disk: Disk,
    artifact: &'static Artifact,
    source: &Path,
    destination: &Path,
    cancelled: &dyn Fn() -> bool,
) -> Result<bool, InstallError> {
    if regular_size(source)? != Some(artifact.bytes) {
        return Ok(false);
    }
    match (disk.link)(source, destination) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) if links_are_unsupported(&error) => {
            fs::copy(source, destination).map_err(InstallError::at(destination))?;
            File::open(destination)
                .and_then(|file| file.sync_all())
                .map_err(InstallError::at(destination))?;
        }
        Err(error) => return Err(InstallError::at(destination)(error)),
    }
    match verify(artifact, destination, cancelled) {
        Ok(()) => Ok(true),
        Err(error) if error.is_damage() => {
            fs::remove_file(destination).map_err(InstallError::at(destination))?;
            Ok(false)
        }
        Err(error) => Err(error),
    }
}

pub(super) fn verify(
    artifact: &'static Artifact,
    path: &Path,
    cancelled: &dyn Fn() -> bool,
) -> Result<(), InstallError> {
    require_size(artifact, path)?;
    let mut file = File::open(path).map_err(InstallError::at(path))?;
    let mut digest = Sha256::new();
    let mut block = vec![0; BLOCK];
    loop {
        check_cancelled(cancelled)?;
        match file.read(&mut block).map_err(InstallError::at(path))? {
            0 => return require_digest(artifact, digest),
            count => digest.update(&block[..count]),
        }
    }
}

pub(super) fn require_size(artifact: &'static Artifact, path: &Path) -> Result<(), InstallError> {
    match regular_size(path)? {
        Some(size) if size == artifact.bytes => Ok(()),
        Some(size) => Err(wrong_size(artifact, size)),
        None => Err(InstallError::Missing {
            path: path.to_owned(),
        }),
    }
}

pub(super) fn sync_folder(path: &Path) -> Result<(), InstallError> {
    if cfg!(unix) {
        File::open(path)
            .and_then(|folder| folder.sync_all())
            .map_err(InstallError::at(path))?;
    }
    Ok(())
}

pub(super) fn write_all(file: &mut File, bytes: &[u8]) -> io::Result<()> {
    file.write_all(bytes)
}

fn regular_size(path: &Path) -> Result<Option<u64>, InstallError> {
    match path.symlink_metadata() {
        Ok(metadata) => Ok(metadata.is_file().then_some(metadata.len())),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(InstallError::at(path)(error)),
    }
}

fn require_digest(artifact: &'static Artifact, digest: Sha256) -> Result<(), InstallError> {
    let actual: String = digest
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    if actual == artifact.sha256 {
        return Ok(());
    }
    Err(InstallError::WrongDigest {
        file: artifact.file,
        expected: artifact.sha256,
        actual,
    })
}

fn wrong_size(artifact: &'static Artifact, received: u64) -> InstallError {
    InstallError::WrongSize {
        file: artifact.file,
        expected: artifact.bytes,
        received,
    }
}

fn links_are_unsupported(error: &io::Error) -> bool {
    const OPERATION_NOT_PERMITTED: i32 = 1;
    matches!(
        error.kind(),
        io::ErrorKind::Unsupported | io::ErrorKind::TooManyLinks
    ) || error.raw_os_error() == Some(OPERATION_NOT_PERMITTED)
}
