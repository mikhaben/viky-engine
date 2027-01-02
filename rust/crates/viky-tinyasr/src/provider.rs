use std::path::{Path, PathBuf};

use viky_stt::Failure;

use crate::catalog::Pack;
use crate::failure::MODEL_MISSING;

pub trait ModelProvider {
    type Lease: AsRef<Path>;

    fn acquire(&self, pack: &'static Pack) -> Result<Self::Lease, Failure>;
}

#[derive(Debug, Clone)]
pub struct Directory {
    pack: &'static Pack,
    path: PathBuf,
}

impl Directory {
    pub fn new(pack: &'static Pack, path: impl Into<PathBuf>) -> Self {
        Self {
            pack,
            path: path.into(),
        }
    }
}

impl ModelProvider for Directory {
    type Lease = PathBuf;

    fn acquire(&self, pack: &'static Pack) -> Result<PathBuf, Failure> {
        if pack.id != self.pack.id {
            return Err(Failure::new(
                MODEL_MISSING,
                format!(
                    "{} holds the {} pack, not {}",
                    self.path.display(),
                    self.pack.id,
                    pack.id
                ),
            ));
        }
        Ok(self.path.clone())
    }
}
