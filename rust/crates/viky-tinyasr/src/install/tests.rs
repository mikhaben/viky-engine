use std::cell::Cell;
use std::error::Error;
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
use std::sync::mpsc::channel;
use std::thread;

use sha2::{Digest, Sha256};

use super::*;

const SHARED: [(&str, &[u8]); 2] = [
    ("voice.gz", b"voice activity weights"),
    ("language.gz", b"language id weights"),
];

static FOLDERS: AtomicU32 = AtomicU32::new(0);

struct Root(PathBuf);

impl Root {
    fn new() -> Self {
        let name = format!(
            "viky-packs-{}-{}",
            std::process::id(),
            FOLDERS.fetch_add(1, Ordering::Relaxed)
        );
        let path = std::env::temp_dir().join(name);
        fs::create_dir(&path).expect("the test folder is new");
        Self(path)
    }

    fn store(&self) -> PackStore {
        self.store_on(Disk {
            link: |source, destination| fs::hard_link(source, destination),
            write: transfer::write_all,
        })
    }

    fn store_on(&self, disk: Disk) -> PackStore {
        PackStore::open_with(&self.0, manifest(), disk).expect("the store opens")
    }

    fn file(&self, pack: &str, file: &str) -> PathBuf {
        self.0.join(pack).join(file)
    }

    fn is_clean(&self) -> bool {
        fs::read_dir(self.0.join(WORK_FOLDER)).map_or(true, |mut entries| entries.next().is_none())
    }
}

impl Drop for Root {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn artifact(file: &'static str, bytes: &[u8]) -> Artifact {
    let digest: String = Sha256::digest(bytes)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    Artifact {
        file,
        bytes: bytes.len() as u64,
        sha256: digest.leak(),
    }
}

fn manifest() -> Manifest {
    let pack = |id, file| Pack {
        id,
        name: id,
        languages: &["en"],
        model: artifact(file, payload(file)),
    };
    let [voice, language] = SHARED.map(|(file, bytes)| &*Box::leak(artifact(file, bytes).into()));
    Manifest {
        packs: vec![pack("one", "one.gz"), pack("two", "two.gz")].leak(),
        shared: [voice, language],
    }
}

fn payload(file: &str) -> &'static [u8] {
    match file {
        "one.gz" => b"the first acoustic model",
        "two.gz" => b"the second acoustic model",
        _ => {
            SHARED
                .iter()
                .find(|(name, _)| *name == file)
                .expect("a known test file")
                .1
        }
    }
}

type WriteBytes = fn(&mut File, &[u8]) -> io::Result<()>;
type Transfer<'a> = dyn FnMut(&str, &[u8], &mut dyn Write) -> Result<(), InstallError> + 'a;

struct Source<'a> {
    files: Vec<String>,
    transfer: Box<Transfer<'a>>,
}

impl<'a> Source<'a> {
    fn new(
        transfer: impl FnMut(&str, &[u8], &mut dyn Write) -> Result<(), InstallError> + 'a,
    ) -> Self {
        Self {
            files: Vec::new(),
            transfer: Box::new(transfer),
        }
    }

    fn honest() -> Self {
        Self::new(|_, bytes, into| {
            for part in bytes.chunks(5) {
                into.write_all(part).map_err(InstallError::transport)?;
            }
            Ok(())
        })
    }
}

impl Fetch for Source<'_> {
    fn get(
        &mut self,
        url: &str,
        expected_bytes: u64,
        into: &mut dyn Write,
        _cancelled: &dyn Fn() -> bool,
    ) -> Result<(), InstallError> {
        let file = url.rsplit('/').next().expect("a file URL").to_owned();
        let bytes = payload(&file);
        assert_eq!(expected_bytes, bytes.len() as u64);
        self.files.push(file.clone());
        (self.transfer)(&file, bytes, into)
    }
}

fn install(store: &PackStore, id: &str, source: &mut Source<'_>) -> Result<(), InstallError> {
    store.install(id, source, &mut |_, _| {}, &|| false)
}

fn installed(store: &PackStore, id: &str) -> Vec<String> {
    let mut source = Source::honest();
    install(store, id, &mut source).expect("an honest source installs");
    source.files
}

fn pack_named(store: &PackStore, id: &str) -> &'static Pack {
    store.inner.pack(id).expect("a test pack")
}

#[cfg(unix)]
fn share_one_file(left: &Path, right: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    let inode = |path: &Path| {
        let metadata = path.metadata().expect("an installed file");
        (metadata.dev(), metadata.ino())
    };
    inode(left) == inode(right)
}

#[test]
fn a_pack_moves_from_absent_to_verified_to_used_to_removed() {
    let root = Root::new();
    let store = root.store();
    assert_eq!(store.status("one").unwrap(), Status::Absent);
    assert_eq!(store.verify("one").unwrap_err().code(), MODEL_MISSING_CODE);

    let mut source = Source::honest();
    let mut progress = Vec::new();
    store
        .install(
            "one",
            &mut source,
            &mut |received, total| progress.push((received, total)),
            &|| false,
        )
        .unwrap();
    assert_eq!(source.files, ["one.gz", "voice.gz", "language.gz"]);
    assert!(progress.windows(2).all(|pair| pair[0].0 <= pair[1].0));
    let total = progress[0].1;
    assert_eq!(progress.iter().filter(|step| step.0 == total).count(), 1);
    assert_eq!(progress.last(), Some(&(total, total)));
    assert_eq!(store.status("one").unwrap(), Status::Verified);
    for file in ["one.gz", "voice.gz", "language.gz"] {
        assert_eq!(fs::read(root.file("one", file)).unwrap(), payload(file));
    }

    let lease = store.acquire(pack_named(&store, "one")).unwrap();
    assert_eq!(lease.as_ref(), root.0.canonicalize().unwrap().join("one"));
    let reopened = root.store();
    assert_eq!(
        reopened.remove("one").unwrap_err().code(),
        "model-operation-in-use"
    );
    assert_eq!(store.status("one").unwrap(), Status::Verified);
    drop(lease);
    store.remove("one").unwrap();
    store.remove("one").unwrap();
    assert_eq!(store.status("one").unwrap(), Status::Absent);
    assert!(root.is_clean());
    assert!(store.acquire(pack_named(&store, "one")).is_err());
}

const MODEL_MISSING_CODE: &str = crate::failure::MODEL_MISSING;

#[test]
fn a_failed_install_publishes_nothing_and_names_its_cause() {
    let broken = |_: &str| InstallError::transport(io::Error::other("connection reset"));
    let full: WriteBytes = |_, _| Err(io::ErrorKind::StorageFull.into());
    let cases: Vec<(&str, Source<'_>, Option<WriteBytes>)> = vec![
        (
            "model-corrupt",
            Source::new(|_, bytes, into| {
                into.write_all(&bytes[1..]).map_err(InstallError::transport)
            }),
            None,
        ),
        (
            "model-corrupt",
            Source::new(|_, bytes, into| {
                into.write_all(bytes).map_err(InstallError::transport)?;
                into.write_all(b"!").expect_err("excess is refused at once");
                Ok(())
            }),
            None,
        ),
        (
            "model-corrupt",
            Source::new(|_, bytes, into| {
                into.write_all(&vec![b'x'; bytes.len()])
                    .map_err(InstallError::transport)
            }),
            None,
        ),
        (
            "model-download-failed",
            Source::new(move |file, bytes, into| {
                into.write_all(&bytes[..3])
                    .map_err(InstallError::transport)?;
                Err(broken(file))
            }),
            None,
        ),
        ("model-disk-full", Source::honest(), Some(full)),
        (
            "model-disk-full",
            Source::new(|_, bytes, into| {
                let _ = into.write_all(bytes);
                Ok(())
            }),
            Some(full),
        ),
    ];
    for (code, mut source, write) in cases {
        let root = Root::new();
        let store = root.store_on(Disk {
            link: |source, destination| fs::hard_link(source, destination),
            write: write.unwrap_or(transfer::write_all),
        });
        let error = install(&store, "one", &mut source).unwrap_err();
        assert_eq!(error.code(), code, "{error}");
        assert_eq!(store.status("one").unwrap(), Status::Absent);
        assert!(root.is_clean());
        drop(store);
        installed(&root.store(), "one");
    }
}

#[test]
fn cancelling_at_any_point_before_publication_leaves_no_pack() {
    let polls = Cell::new(0);
    let root = Root::new();
    let count = || {
        polls.set(polls.get() + 1);
        false
    };
    root.store()
        .install("one", &mut Source::honest(), &mut |_, _| {}, &count)
        .unwrap();
    let total = polls.get();
    assert!(total > 10);
    for stop_at in 1..=total {
        let root = Root::new();
        let store = root.store();
        let polls = Cell::new(0);
        let error = store
            .install("one", &mut Source::honest(), &mut |_, _| {}, &|| {
                polls.set(polls.get() + 1);
                polls.get() >= stop_at
            })
            .unwrap_err();
        assert!(matches!(error, InstallError::Cancelled), "{error}");
        assert_eq!(store.status("one").unwrap(), Status::Absent);
        assert!(root.is_clean());
    }
}

#[test]
fn a_second_pack_links_the_common_files_and_survives_the_first() {
    let root = Root::new();
    let store = root.store();
    installed(&store, "one");
    assert_eq!(installed(&store, "two"), ["two.gz"]);
    #[cfg(unix)]
    for (file, _) in SHARED {
        assert!(share_one_file(
            &root.file("one", file),
            &root.file("two", file)
        ));
    }
    store.remove("one").unwrap();
    store.verify("two").unwrap();
    assert_eq!(installed(&store, "one"), ["one.gz"]);
}

#[test]
fn simultaneous_installs_download_every_file_once() {
    for (ids, expected) in [(["one", "two"], 4), (["one", "one"], 3)] {
        let root = Root::new();
        let store = root.store();
        let (started, has_started) = channel();
        let downloads = AtomicUsize::new(0);
        thread::scope(|scope| {
            let downloads = &downloads;
            let first = store.clone();
            scope.spawn(move || {
                let mut source = Source::new(|_, bytes, into| {
                    downloads.fetch_add(1, Ordering::Relaxed);
                    let _ = started.send(());
                    into.write_all(bytes).map_err(InstallError::transport)
                });
                install(&first, ids[0], &mut source).unwrap();
            });
            has_started.recv().unwrap();
            let mut source = Source::new(|_, bytes, into| {
                downloads.fetch_add(1, Ordering::Relaxed);
                into.write_all(bytes).map_err(InstallError::transport)
            });
            install(&store, ids[1], &mut source).unwrap();
        });
        assert_eq!(downloads.load(Ordering::Relaxed), expected);
        for id in ids {
            store.verify(id).unwrap();
        }
    }
}

#[test]
fn a_running_install_leaves_status_readable_and_waiting_cancellable() {
    let root = Root::new();
    let store = root.store();
    installed(&store, "two");
    let (started, has_started) = channel();
    let (release, released) = channel::<()>();
    thread::scope(|scope| {
        let first = store.clone();
        scope.spawn(move || {
            let mut source = Source::new(|_, bytes, into| {
                started.send(()).unwrap();
                released.recv().unwrap();
                into.write_all(bytes).map_err(InstallError::transport)
            });
            install(&first, "one", &mut source).unwrap();
        });
        has_started.recv().unwrap();
        assert_eq!(store.status("one").unwrap(), Status::Installing);
        assert_eq!(store.status("two").unwrap(), Status::Verified);
        let using_another_pack = store.acquire(pack_named(&store, "two")).unwrap();
        drop(using_another_pack);
        assert_eq!(
            store.acquire(pack_named(&store, "one")).unwrap_err().code,
            "model-install-in-flight"
        );
        assert!(matches!(
            store.remove("two").unwrap_err(),
            InstallError::Busy { .. }
        ));
        let polls = Cell::new(0);
        let waited = store.install("two", &mut Source::honest(), &mut |_, _| {}, &|| {
            polls.set(polls.get() + 1);
            polls.get() > 2
        });
        assert!(matches!(waited.unwrap_err(), InstallError::Cancelled));
        release.send(()).unwrap();
    });
    assert_eq!(store.status("one").unwrap(), Status::Verified);
    store.remove("two").unwrap();
}

#[test]
fn only_a_disk_without_links_gets_a_verified_copy() {
    let root = Root::new();
    let store = root.store_on(Disk {
        link: |_, _| Err(io::ErrorKind::Unsupported.into()),
        write: transfer::write_all,
    });
    installed(&store, "one");
    assert_eq!(installed(&store, "two"), ["two.gz"]);
    #[cfg(unix)]
    assert!(!share_one_file(
        &root.file("one", "voice.gz"),
        &root.file("two", "voice.gz")
    ));
    store.verify("two").unwrap();

    let root = Root::new();
    let store = root.store_on(Disk {
        link: |_, _| Err(io::ErrorKind::StorageFull.into()),
        write: transfer::write_all,
    });
    installed(&store, "one");
    let error = install(&store, "two", &mut Source::honest()).unwrap_err();
    assert_eq!(error.code(), "model-disk-full");
    assert_eq!(store.status("two").unwrap(), Status::Absent);
}

#[test]
fn a_damaged_sibling_is_never_reused_or_rewritten() {
    let root = Root::new();
    let store = root.store();
    installed(&store, "one");
    let damaged = vec![b'x'; payload("voice.gz").len()];
    fs::write(root.file("one", "voice.gz"), &damaged).unwrap();
    assert_eq!(installed(&store, "two"), ["two.gz", "voice.gz"]);
    assert_eq!(fs::read(root.file("one", "voice.gz")).unwrap(), damaged);
    assert_eq!(store.verify("one").unwrap_err().code(), "model-corrupt");
    assert_eq!(
        store.acquire(pack_named(&store, "one")).unwrap_err().code,
        "model-corrupt"
    );
    assert_eq!(installed(&store, "one"), Vec::<String>::new());
    store.verify("one").unwrap();
}

#[test]
fn a_folder_from_an_earlier_version_is_adopted_without_a_download() {
    let root = Root::new();
    let store = root.store();
    fs::create_dir(root.0.join("one")).unwrap();
    for file in ["one.gz", "voice.gz", "language.gz"] {
        fs::write(root.file("one", file), payload(file)).unwrap();
    }
    assert_eq!(store.status("one").unwrap(), Status::Unverified);
    assert!(installed(&store, "one").is_empty());
    assert_eq!(store.status("one").unwrap(), Status::Verified);
    fs::write(root.file("one", "one.gz"), b"short").unwrap();
    assert_eq!(store.status("one").unwrap(), Status::Damaged);
}

#[test]
fn a_failed_repair_keeps_the_folder_it_could_not_replace() {
    let root = Root::new();
    let store = root.store();
    fs::create_dir(root.0.join("one")).unwrap();
    fs::write(root.file("one", "one.gz"), b"partial").unwrap();
    let mut source = Source::new(|_, _, _| Err(InstallError::transport("offline")));
    install(&store, "one", &mut source).unwrap_err();
    assert_eq!(fs::read(root.file("one", "one.gz")).unwrap(), b"partial");
    assert!(root.is_clean());
}

#[test]
fn an_interrupted_replacement_is_settled_by_the_next_change() {
    let root = Root::new();
    let store = root.store();
    installed(&store, "one");
    installed(&store, "two");
    let work = root.0.join(WORK_FOLDER);
    fs::rename(root.0.join("one"), work.join("one.previous")).unwrap();
    fs::create_dir(work.join("one")).unwrap();
    fs::create_dir(work.join("two.removed")).unwrap();
    store.remove("two").unwrap();
    store.verify("one").unwrap();
    assert!(root.is_clean());
}

#[cfg(unix)]
#[test]
fn links_inside_the_store_are_never_followed() {
    use std::os::unix::fs::symlink;
    let root = Root::new();
    let outside = Root::new();
    fs::write(outside.0.join("kept"), payload("voice.gz")).unwrap();
    let store = root.store();
    symlink(&outside.0, root.0.join("one")).unwrap();
    for error in [
        store.remove("one").unwrap_err(),
        install(&store, "one", &mut Source::honest()).unwrap_err(),
    ] {
        assert!(
            matches!(error, InstallError::NotAPackFolder { .. }),
            "{error}"
        );
    }

    fs::create_dir(root.0.join("two")).unwrap();
    symlink(outside.0.join("kept"), root.file("two", "voice.gz")).unwrap();
    assert_eq!(store.status("two").unwrap(), Status::Damaged);
    assert_eq!(installed(&store, "two").len(), 3);
    assert!(
        root.file("two", "voice.gz")
            .symlink_metadata()
            .unwrap()
            .is_file()
    );
    assert_eq!(
        fs::read(outside.0.join("kept")).unwrap(),
        payload("voice.gz")
    );
}

#[test]
fn an_unknown_pack_or_relative_root_is_refused() {
    let root = Root::new();
    let store = root.store();
    assert_eq!(store.status("../one").unwrap_err().code(), "model-unknown");
    assert_eq!(
        PackStore::open("packs").unwrap_err().code(),
        "model-path-invalid"
    );
    let error = InstallError::transport(io::Error::other("reset"));
    assert!(error.source().is_some());
}
