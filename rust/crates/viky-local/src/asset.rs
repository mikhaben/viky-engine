use std::ffi::CString;
use std::io::ErrorKind;
use std::path::Path;
use std::{fs, io};

use crate::failure::LocalFailure;

pub(crate) fn require_file(asset: &'static str, path: &Path) -> Result<(), LocalFailure> {
    match fs::metadata(path) {
        Ok(metadata) if metadata.is_file() => Ok(()),
        Ok(_) => Err(LocalFailure::AssetPathUnsupported {
            asset,
            path: path.to_owned(),
            reason: "is not a regular file",
        }),
        Err(error) if error.kind() == ErrorKind::NotFound => Err(LocalFailure::AssetMissing {
            asset,
            path: path.to_owned(),
        }),
        Err(error) => Err(unreadable(asset, path, error)),
    }
}

pub(crate) fn native_path(asset: &'static str, path: &Path) -> Result<CString, LocalFailure> {
    require_file(asset, path)?;
    let unsupported = |reason| LocalFailure::AssetPathUnsupported {
        asset,
        path: path.to_owned(),
        reason,
    };
    let text = path
        .to_str()
        .ok_or_else(|| unsupported("is not valid UTF-8"))?;
    CString::new(text).map_err(|_| unsupported("contains a NUL character"))
}

pub(crate) fn native_list_path(asset: &'static str, path: &Path) -> Result<CString, LocalFailure> {
    let native = native_path(asset, path)?;
    if native.as_bytes().contains(&b',') {
        return Err(LocalFailure::AssetPathUnsupported {
            asset,
            path: path.to_owned(),
            reason: "contains a comma, which the runtime reads as a list separator",
        });
    }
    Ok(native)
}

pub(crate) fn unreadable(asset: &'static str, path: &Path, source: io::Error) -> LocalFailure {
    LocalFailure::AssetUnreadable {
        asset,
        path: path.to_owned(),
        source,
    }
}
