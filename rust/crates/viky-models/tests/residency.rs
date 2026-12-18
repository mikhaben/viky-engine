use std::fs;
use std::path::{Path, PathBuf};
use std::process;
use std::sync::atomic::{AtomicU64, Ordering};

use viky_models::{Claim, InstallInterest, ModelKey, Operation, Refusal, Residency};

static NEXT_DIRECTORY: AtomicU64 = AtomicU64::new(1);

struct TemporaryRoot(PathBuf);

impl TemporaryRoot {
    #[expect(
        clippy::unwrap_used,
        reason = "frozen when this crate joined the workspace lints"
    )]
    fn new() -> Self {
        let name = format!(
            "viky-models-{}-{}",
            process::id(),
            NEXT_DIRECTORY.fetch_add(1, Ordering::Relaxed)
        );
        let path = std::env::temp_dir().join(name);
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TemporaryRoot {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[expect(
    clippy::unwrap_used,
    reason = "frozen when this crate joined the workspace lints"
)]
fn pocket(root: &TemporaryRoot) -> ModelKey {
    ModelKey::resolve("pockettts", "english", &root.path().join("pocket-tts/en")).unwrap()
}

#[expect(
    clippy::unwrap_used,
    reason = "frozen when this crate joined the workspace lints"
)]
fn begin(models: &mut Residency, operation: Operation, key: &ModelKey) -> Claim {
    let grant = models.begin(operation, key.clone()).unwrap();
    assert!(!grant.joined);
    grant.claim
}

#[expect(
    clippy::unwrap_used,
    reason = "frozen when this crate joined the workspace lints"
)]
fn refused(models: &mut Residency, operation: Operation, key: &ModelKey) -> Refusal {
    models.begin(operation, key.clone()).unwrap_err()
}

#[test]
fn clone_and_synthesis_share_a_model_and_both_keep_it_from_removal_and_unload() {
    let root = TemporaryRoot::new();
    let key = pocket(&root);
    let mut models = Residency::new();
    let synthesis = begin(&mut models, Operation::Lease, &key);
    let clone = begin(&mut models, Operation::Lease, &key);

    models.finish(synthesis).unwrap();
    for operation in [Operation::Remove, Operation::Unload, Operation::Install] {
        let refusal = refused(&mut models, operation, &key);
        assert_eq!(refusal.failure.code(), "model-operation-in-use");
        assert_eq!(refusal.wait_for, None);
    }

    models.finish(clone).unwrap();
    begin(&mut models, Operation::Remove, &key);
}

#[test]
fn concurrent_installs_share_one_transfer_until_the_last_caller_leaves() {
    let root = TemporaryRoot::new();
    let key = pocket(&root);
    let mut models = Residency::new();
    let transfer = begin(&mut models, Operation::Install, &key);
    let second = models.begin(Operation::Install, key.clone()).unwrap();
    assert_eq!((second.claim, second.joined), (transfer, true));

    assert_eq!(
        models.leave_install(transfer).unwrap(),
        InstallInterest::Wanted
    );
    assert_eq!(
        refused(&mut models, Operation::Remove, &key).failure.code(),
        "model-operation-in-use"
    );
    assert_eq!(
        models.leave_install(transfer).unwrap(),
        InstallInterest::Abandoned
    );
    assert_eq!(
        models.leave_install(transfer).unwrap_err().code(),
        "model-claim-stale"
    );
}

#[test]
fn an_abandoned_install_is_waited_for_and_never_joined_or_used() {
    let root = TemporaryRoot::new();
    let key = pocket(&root);
    let mut models = Residency::new();
    let transfer = begin(&mut models, Operation::Install, &key);
    models.leave_install(transfer).unwrap();

    for operation in [Operation::Install, Operation::Remove] {
        assert_eq!(
            refused(&mut models, operation, &key).wait_for,
            Some(transfer)
        );
    }
    let lease = refused(&mut models, Operation::Lease, &key);
    assert_eq!(lease.failure.code(), "model-install-in-flight");
    assert_eq!(lease.wait_for, None);

    models.finish(transfer).unwrap();
    let retry = begin(&mut models, Operation::Install, &key);
    assert_ne!(retry, transfer);
    assert_eq!(
        models.finish(transfer).unwrap_err().code(),
        "model-claim-stale"
    );
    assert_eq!(
        models.leave_install(retry).unwrap(),
        InstallInterest::Abandoned
    );
}

#[test]
fn nothing_enters_a_model_that_is_being_installed_or_removed() {
    let root = TemporaryRoot::new();
    let key = pocket(&root);
    let mut models = Residency::new();
    let transfer = begin(&mut models, Operation::Install, &key);
    assert_eq!(
        refused(&mut models, Operation::Lease, &key).failure.code(),
        "model-install-in-flight"
    );
    models.finish(transfer).unwrap();

    let removal = begin(&mut models, Operation::Remove, &key);
    for operation in [
        Operation::Lease,
        Operation::Install,
        Operation::Remove,
        Operation::Unload,
    ] {
        let refusal = refused(&mut models, operation, &key);
        assert_eq!(refusal.failure.code(), "model-removal-in-progress");
        assert_eq!(refusal.wait_for, None);
    }
    models.finish(removal).unwrap();
    begin(&mut models, Operation::Lease, &key);
}

#[test]
fn a_caller_waits_for_an_eviction_instead_of_failing() {
    let root = TemporaryRoot::new();
    let key = pocket(&root);
    let mut models = Residency::new();
    let eviction = begin(&mut models, Operation::Unload, &key);
    for operation in [
        Operation::Lease,
        Operation::Install,
        Operation::Remove,
        Operation::Unload,
    ] {
        assert_eq!(
            refused(&mut models, operation, &key).wait_for,
            Some(eviction)
        );
    }
    models.finish(eviction).unwrap();
    assert!(models.is_idle());
    begin(&mut models, Operation::Lease, &key);
}

#[test]
fn a_shared_parent_keeps_models_apart_while_nested_folders_exclude_each_other() {
    let root = TemporaryRoot::new();
    let models_root = root.path().join("Models");
    let mut models = Residency::new();
    let kokoro = ModelKey::resolve("kokoro", "english", &models_root.join("kokoro")).unwrap();
    let longer = ModelKey::resolve("kokoro", "english", &models_root.join("kokoro-ane")).unwrap();
    let parent = ModelKey::resolve("fluidaudio", "all", &models_root).unwrap();

    begin(&mut models, Operation::Lease, &kokoro);
    begin(&mut models, Operation::Remove, &longer);
    assert_eq!(
        refused(&mut models, Operation::Remove, &parent)
            .failure
            .code(),
        "model-operation-in-use"
    );
}

#[test]
fn two_names_for_one_folder_cannot_install_at_the_same_time() {
    let root = TemporaryRoot::new();
    let folder = root.path().join("models/argmaxinc/whisperkit-coreml/small");
    let bare = ModelKey::resolve("whisperkit", "small", &folder).unwrap();
    let qualified =
        ModelKey::resolve("whisperkit", "argmaxinc/whisperkit-coreml|small", &folder).unwrap();
    let mut models = Residency::new();
    begin(&mut models, Operation::Install, &bare);
    let refusal = refused(&mut models, Operation::Install, &qualified);
    assert_eq!(refusal.failure.code(), "model-install-in-flight");
    assert_eq!(refusal.wait_for, None);
}

#[test]
fn a_folder_keeps_its_identity_when_the_install_creates_it() {
    let root = TemporaryRoot::new();
    let folder = root.path().join("pocket-tts/en");
    let before = pocket(&root);
    fs::create_dir_all(&folder).unwrap();
    let after = pocket(&root);
    assert_eq!(before, after);
}

#[cfg(unix)]
#[test]
fn a_symbolic_link_resolves_to_the_folder_it_points_at() {
    let root = TemporaryRoot::new();
    let actual = root.path().join("actual");
    let alias = root.path().join("alias");
    fs::create_dir_all(&actual).unwrap();
    std::os::unix::fs::symlink(&actual, &alias).unwrap();
    let mut models = Residency::new();
    let direct = ModelKey::resolve("parakeet", "v3", &actual.join("v3")).unwrap();
    let linked = ModelKey::resolve("parakeet", "v3", &alias.join("v3")).unwrap();

    begin(&mut models, Operation::Lease, &linked);
    assert_eq!(
        refused(&mut models, Operation::Remove, &direct)
            .failure
            .code(),
        "model-operation-in-use"
    );
}

#[cfg(unix)]
#[test]
fn a_missing_folder_cannot_climb_out_of_its_parent() {
    let root = TemporaryRoot::new();
    let folder = root.path().join("missing/../v3");
    let failure = ModelKey::resolve("parakeet", "v3", &folder).unwrap_err();
    assert_eq!(failure.code(), "model-path-invalid");
}

#[test]
fn a_key_needs_a_name_and_an_absolute_folder() {
    let root = TemporaryRoot::new();
    let code = |family: &str, variant: &str, folder: &Path| {
        ModelKey::resolve(family, variant, folder)
            .unwrap_err()
            .code()
    };
    assert_eq!(code("", "v3", root.path()), "model-unknown");
    assert_eq!(code("parakeet", "", root.path()), "model-unknown");
    assert_eq!(
        code("parakeet", "v3", Path::new("models/v3")),
        "model-path-invalid"
    );
}
