use std::ffi::{CStr, c_void};
use std::path::Path;
use std::ptr::NonNull;

pub(crate) struct ResidentLibrary {
    handle: NonNull<c_void>,
}

impl ResidentLibrary {
    pub(crate) fn load(absolute_path: &Path) -> Result<Self, String> {
        system::open(absolute_path).map(|handle| Self { handle })
    }

    pub(crate) fn symbol(&self, name: &CStr) -> Result<NonNull<c_void>, String> {
        system::symbol(self.handle, name)
    }
}

#[cfg(unix)]
mod system {
    use std::ffi::{CStr, CString, c_char, c_int, c_void};
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;
    use std::ptr::NonNull;

    const RTLD_NOW: c_int = 0x2;
    #[cfg(target_vendor = "apple")]
    const RTLD_LOCAL: c_int = 0x4;
    #[cfg(not(target_vendor = "apple"))]
    const RTLD_LOCAL: c_int = 0;

    #[cfg_attr(target_os = "linux", link(name = "dl"))]
    unsafe extern "C" {
        fn dlopen(path: *const c_char, flags: c_int) -> *mut c_void;
        fn dlsym(handle: *mut c_void, name: *const c_char) -> *mut c_void;
        fn dlerror() -> *const c_char;
    }

    pub(super) fn open(path: &Path) -> Result<NonNull<c_void>, String> {
        let path = CString::new(path.as_os_str().as_bytes())
            .map_err(|_| "the path contains a NUL character".to_owned())?;
        NonNull::new(unsafe { dlopen(path.as_ptr(), RTLD_NOW | RTLD_LOCAL) }).ok_or_else(last_error)
    }

    pub(super) fn symbol(handle: NonNull<c_void>, name: &CStr) -> Result<NonNull<c_void>, String> {
        NonNull::new(unsafe { dlsym(handle.as_ptr(), name.as_ptr()) }).ok_or_else(last_error)
    }

    fn last_error() -> String {
        let message = unsafe { dlerror() };
        if message.is_null() {
            return "the system loader gave no reason".to_owned();
        }
        unsafe { CStr::from_ptr(message) }
            .to_string_lossy()
            .into_owned()
    }
}

#[cfg(windows)]
mod system {
    use std::ffi::{CStr, c_char, c_void};
    use std::io;
    use std::os::windows::ffi::OsStrExt;
    use std::path::Path;
    use std::ptr::{self, NonNull};

    const LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR: u32 = 0x100;
    const LOAD_LIBRARY_SEARCH_DEFAULT_DIRS: u32 = 0x1000;

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn LoadLibraryExW(path: *const u16, reserved: *mut c_void, flags: u32) -> *mut c_void;
        fn GetProcAddress(module: *mut c_void, name: *const c_char) -> *mut c_void;
    }

    pub(super) fn open(path: &Path) -> Result<NonNull<c_void>, String> {
        let mut path: Vec<u16> = path.as_os_str().encode_wide().collect();
        if path.contains(&0) {
            return Err("the path contains a NUL character".to_owned());
        }
        path.push(0);
        let flags = LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS;
        NonNull::new(unsafe { LoadLibraryExW(path.as_ptr(), ptr::null_mut(), flags) })
            .ok_or_else(last_error)
    }

    pub(super) fn symbol(handle: NonNull<c_void>, name: &CStr) -> Result<NonNull<c_void>, String> {
        NonNull::new(unsafe { GetProcAddress(handle.as_ptr(), name.as_ptr()) })
            .ok_or_else(last_error)
    }

    fn last_error() -> String {
        io::Error::last_os_error().to_string()
    }
}
