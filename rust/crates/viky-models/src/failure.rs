use std::error::Error;
use std::fmt;
use std::io;
use std::path::PathBuf;

#[derive(Debug)]
#[non_exhaustive]
pub enum ModelFailure {
    InUse { variant: String },
    Installing { variant: String },
    Removing { variant: String },
    Unloading { variant: String },
    UnnamedModel { family: String, variant: String },
    RelativeRoot { root: PathBuf },
    UnresolvedRoot { root: PathBuf, source: io::Error },
    StaleClaim,
}

impl ModelFailure {
    pub fn code(&self) -> &'static str {
        match self {
            Self::InUse { .. } => "model-operation-in-use",
            Self::Installing { .. } => "model-install-in-flight",
            Self::Removing { .. } => "model-removal-in-progress",
            Self::Unloading { .. } => "model-unload-in-progress",
            Self::UnnamedModel { .. } => "model-unknown",
            Self::RelativeRoot { .. } | Self::UnresolvedRoot { .. } => "model-path-invalid",
            Self::StaleClaim => "model-claim-stale",
        }
    }
}

impl fmt::Display for ModelFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InUse { variant } => write!(
                f,
                "The selected model {variant} is still in use; retry after its work finishes"
            ),
            Self::Installing { variant } => {
                write!(f, "The selected model {variant} is already installing")
            }
            Self::Removing { variant } => write!(
                f,
                "The selected model {variant} is being removed; retry after removal finishes"
            ),
            Self::Unloading { variant } => write!(
                f,
                "The selected model {variant} is leaving memory; retry after it finishes"
            ),
            Self::UnnamedModel { family, variant } => write!(
                f,
                "a model needs a family and a variant; got \"{family}\" and \"{variant}\""
            ),
            Self::RelativeRoot { root } => write!(
                f,
                "model directory {} must be absolute and stay inside its parent",
                root.display()
            ),
            Self::UnresolvedRoot { root, source } => {
                write!(
                    f,
                    "cannot resolve model directory {}: {source}",
                    root.display()
                )
            }
            Self::StaleClaim => f.write_str("the model claim was already finished"),
        }
    }
}

impl Error for ModelFailure {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::UnresolvedRoot { source, .. } => Some(source),
            Self::InUse { .. }
            | Self::Installing { .. }
            | Self::Removing { .. }
            | Self::Unloading { .. }
            | Self::UnnamedModel { .. }
            | Self::RelativeRoot { .. }
            | Self::StaleClaim => None,
        }
    }
}
