use std::error::Error;
use std::fmt;
use std::io;
use std::path::{Path, PathBuf};

use viky_models::ModelFailure;
use viky_stt::Failure;

use crate::failure::MODEL_MISSING;

#[derive(Debug)]
#[non_exhaustive]
pub enum InstallError {
    UnknownPack {
        id: String,
    },
    Missing {
        path: PathBuf,
    },
    Model(ModelFailure),
    Busy {
        root: PathBuf,
    },
    Cancelled,
    Transport(Box<dyn Error + Send + Sync>),
    WrongSize {
        file: &'static str,
        expected: u64,
        received: u64,
    },
    WrongDigest {
        file: &'static str,
        expected: &'static str,
        actual: String,
    },
    NotAPackFolder {
        path: PathBuf,
    },
    Io {
        path: PathBuf,
        source: io::Error,
    },
}

impl InstallError {
    pub fn transport(source: impl Into<Box<dyn Error + Send + Sync>>) -> Self {
        Self::Transport(source.into())
    }

    pub fn code(&self) -> &'static str {
        match self {
            Self::UnknownPack { .. } => "model-unknown",
            Self::Missing { .. } => MODEL_MISSING,
            Self::Model(failure) => failure.code(),
            Self::Busy { .. } => "model-store-busy",
            Self::Cancelled => "model-download-cancelled",
            Self::Transport(_) => "model-download-failed",
            Self::WrongSize { .. } | Self::WrongDigest { .. } => "model-corrupt",
            Self::NotAPackFolder { .. } => "model-path-invalid",
            Self::Io { source, .. } if source.kind() == io::ErrorKind::StorageFull => {
                "model-disk-full"
            }
            Self::Io { .. } => "model-storage-failed",
        }
    }

    pub(super) fn is_damage(&self) -> bool {
        matches!(
            self,
            Self::Missing { .. } | Self::WrongSize { .. } | Self::WrongDigest { .. }
        )
    }

    pub(super) fn at(path: &Path) -> impl FnOnce(io::Error) -> Self {
        move |source| Self::Io {
            path: path.to_owned(),
            source,
        }
    }

    pub(super) fn not_undone(path: &Path, cause: &Self, failed: &io::Error) -> Self {
        let detail = format!("{cause}; putting the earlier state back also failed: {failed}");
        Self::at(path)(io::Error::new(failed.kind(), detail))
    }
}

impl fmt::Display for InstallError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnknownPack { id } => write!(formatter, "{id} is not in the TinyASR catalogue"),
            Self::Missing { path } => write!(formatter, "TinyASR needs {}", path.display()),
            Self::Model(failure) => failure.fmt(formatter),
            Self::Busy { root } => write!(
                formatter,
                "another install or removal is changing {}; retry when it finishes",
                root.display()
            ),
            Self::Cancelled => formatter.write_str("the TinyASR install was cancelled"),
            Self::Transport(source) => {
                write!(formatter, "the TinyASR download failed: {source}")
            }
            Self::WrongSize {
                file,
                expected,
                received,
            } => write!(
                formatter,
                "{file} must be a regular file of {expected} bytes, received {received}"
            ),
            Self::WrongDigest {
                file,
                expected,
                actual,
            } => write!(
                formatter,
                "{file} has SHA-256 {actual}, expected {expected}"
            ),
            Self::NotAPackFolder { path } => write!(
                formatter,
                "{} is not a plain folder; move it away before changing this pack",
                path.display()
            ),
            Self::Io { path, source } => write!(formatter, "{}: {source}", path.display()),
        }
    }
}

impl Error for InstallError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Model(failure) => Some(failure),
            Self::Transport(source) => Some(source.as_ref()),
            Self::Io { source, .. } => Some(source),
            Self::UnknownPack { .. }
            | Self::Missing { .. }
            | Self::Busy { .. }
            | Self::Cancelled
            | Self::WrongSize { .. }
            | Self::WrongDigest { .. }
            | Self::NotAPackFolder { .. } => None,
        }
    }
}

impl From<ModelFailure> for InstallError {
    fn from(failure: ModelFailure) -> Self {
        Self::Model(failure)
    }
}

impl From<InstallError> for Failure {
    fn from(error: InstallError) -> Self {
        Self::new(error.code(), error.to_string())
    }
}
