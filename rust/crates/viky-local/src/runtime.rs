use std::ffi::{CStr, c_char};
use std::path::{self, Path, PathBuf};

use crate::asset::{require_file, unreadable};
use crate::bindings::{Api, MissingSymbol, version_function};
use crate::failure::LocalFailure;
use crate::library::ResidentLibrary;

pub const RUNTIME_VERSION: &str = "2.0.1";

const ASSET: &str = "speech runtime";

#[derive(Debug)]
pub struct Runtime {
    pub(crate) api: Api,
    library: PathBuf,
}

impl Runtime {
    pub fn load(library: &Path) -> Result<Self, LocalFailure> {
        require_file(ASSET, library)?;
        let library = path::absolute(library).map_err(|error| unreadable(ASSET, library, error))?;
        let resident =
            ResidentLibrary::load(&library).map_err(|reason| LocalFailure::RuntimeNotLoaded {
                path: library.clone(),
                reason,
            })?;
        let missing = |MissingSymbol { symbol, reason }| LocalFailure::RuntimeSymbolMissing {
            path: library.clone(),
            symbol,
            reason,
        };
        let version = version_function(&resident).map_err(missing)?;
        unsafe { require_version(&library, version()) }?;
        let api = Api::resolve(&resident).map_err(missing)?;
        Ok(Self { api, library })
    }

    pub fn library(&self) -> &Path {
        &self.library
    }

    #[cfg(test)]
    pub(crate) fn scripted(api: Api) -> Self {
        Self {
            api,
            library: PathBuf::from("scripted"),
        }
    }
}

unsafe fn require_version(library: &Path, reported: *const c_char) -> Result<(), LocalFailure> {
    let actual = if reported.is_null() {
        "of unknown version".to_owned()
    } else {
        unsafe { CStr::from_ptr(reported) }
            .to_string_lossy()
            .into_owned()
    };
    if actual == RUNTIME_VERSION {
        return Ok(());
    }
    Err(LocalFailure::RuntimeVersionMismatch {
        path: library.to_owned(),
        required: RUNTIME_VERSION,
        actual,
    })
}

#[cfg(test)]
mod tests {
    use std::ptr;

    use super::*;

    #[test]
    fn only_the_version_the_bindings_describe_is_accepted() {
        let library = Path::new("runtime");
        assert!(unsafe { require_version(library, c"2.0.1".as_ptr()) }.is_ok());
        for reported in [
            c"2.0.0".as_ptr(),
            c"2.0.10".as_ptr(),
            c"".as_ptr(),
            ptr::null(),
        ] {
            let failure = unsafe { require_version(library, reported) }.unwrap_err();
            assert_eq!(failure.code(), "local-runtime-version-mismatch");
        }
    }
}
