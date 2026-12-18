use std::io;
use std::path::{Component, Path, PathBuf};

use crate::failure::ModelFailure;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelKey {
    family: String,
    variant: String,
    root: PathBuf,
}

impl ModelKey {
    pub fn resolve(
        family: impl Into<String>,
        variant: impl Into<String>,
        root: &Path,
    ) -> Result<Self, ModelFailure> {
        let (family, variant) = (family.into(), variant.into());
        if family.is_empty() || variant.is_empty() {
            return Err(ModelFailure::UnnamedModel { family, variant });
        }
        Ok(Self {
            family,
            variant,
            root: canonical_root(root)?,
        })
    }

    pub fn family(&self) -> &str {
        &self.family
    }

    pub fn variant(&self) -> &str {
        &self.variant
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub(crate) fn shares_files_with(&self, other: &Self) -> bool {
        self.root.starts_with(&other.root) || other.root.starts_with(&self.root)
    }
}

fn canonical_root(root: &Path) -> Result<PathBuf, ModelFailure> {
    let relative = || ModelFailure::RelativeRoot {
        root: root.to_owned(),
    };
    if !root.is_absolute() {
        return Err(relative());
    }
    let mut missing = Vec::new();
    let mut existing = root;
    loop {
        match existing.canonicalize() {
            Ok(mut resolved) => {
                resolved.extend(missing.into_iter().rev());
                return Ok(resolved);
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                let Some(Component::Normal(name)) = existing.components().next_back() else {
                    return Err(relative());
                };
                missing.push(name);
                existing = existing.parent().ok_or_else(relative)?;
            }
            Err(source) => {
                return Err(ModelFailure::UnresolvedRoot {
                    root: root.to_owned(),
                    source,
                });
            }
        }
    }
}
