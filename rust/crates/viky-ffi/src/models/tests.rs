use std::collections::BTreeMap;
use std::ptr;

use super::abi::*;
use super::{
    registry, ve_models_begin, ve_models_close, ve_models_create, ve_models_finish,
    ve_models_leave, ve_models_release,
};
use crate::abi::{
    VE_ABI_REVISION, VE_STATUS_INCOMPATIBLE_ABI, VE_STATUS_INVALID_INPUT, VE_STATUS_OK,
    VE_STATUS_POISONED, VE_STATUS_STALE_HANDLE, VeText,
};

const HEADER: &str = include_str!("../../../../../Bindings/Swift/Headers/VikyModels.h");

fn create() -> u64 {
    let mut coordinator = 0;
    let status = unsafe { ve_models_create(VE_ABI_REVISION, &raw mut coordinator) };
    assert_eq!(status, VE_STATUS_OK);
    coordinator
}

fn borrowed(text: &str) -> VeText {
    VeText {
        data: text.as_ptr(),
        count: text.len() as u64,
        present: 1,
        reserved: 0,
    }
}

fn root() -> String {
    std::env::temp_dir()
        .join("viky-models-bridge/pocket")
        .to_str()
        .unwrap()
        .to_owned()
}

#[derive(Debug, PartialEq, Eq)]
struct Answer {
    status: i32,
    outcome: u32,
    claim: u64,
    wait_for: u64,
    code: Option<String>,
}

fn begin_with(coordinator: u64, operation: u32, key: &VeModelsKey) -> Answer {
    let mut reply = VeModelsReply::EMPTY;
    let status = unsafe { ve_models_begin(coordinator, operation, key, &raw mut reply) };
    let code = (reply.code.present == 1).then(|| {
        let count = usize::try_from(reply.code.count).unwrap();
        let bytes = unsafe { std::slice::from_raw_parts(reply.code.data, count) };
        assert!(reply.message.count > 0);
        String::from_utf8(bytes.to_vec()).unwrap()
    });
    let answer = Answer {
        status,
        outcome: reply.outcome,
        claim: reply.claim,
        wait_for: reply.wait_for,
        code,
    };
    unsafe {
        ve_models_release(&raw mut reply);
        ve_models_release(&raw mut reply);
    }
    assert!(reply.storage.is_null());
    answer
}

fn begin(coordinator: u64, operation: u32) -> Answer {
    let root = root();
    let key = VeModelsKey {
        family: borrowed("pockettts"),
        variant: borrowed("english"),
        root: borrowed(&root),
    };
    begin_with(coordinator, operation, &key)
}

#[test]
fn a_refusal_crosses_with_its_code_and_the_claim_to_wait_for() {
    let coordinator = create();
    let install = begin(coordinator, VE_MODELS_OPERATION_INSTALL);
    assert_eq!(
        (install.status, install.outcome, install.code),
        (VE_STATUS_OK, VE_MODELS_OUTCOME_GRANTED, None)
    );
    let joined = begin(coordinator, VE_MODELS_OPERATION_INSTALL);
    assert_eq!(
        (joined.outcome, joined.claim),
        (VE_MODELS_OUTCOME_JOINED, install.claim)
    );

    let lease = begin(coordinator, VE_MODELS_OPERATION_LEASE);
    assert_eq!(lease.outcome, VE_MODELS_OUTCOME_REFUSED);
    assert_eq!(lease.code.as_deref(), Some("model-install-in-flight"));
    assert_eq!((lease.claim, lease.wait_for), (0, 0));

    let mut abandoned = u32::MAX;
    for expected in [0, 1] {
        let status = unsafe { ve_models_leave(coordinator, install.claim, &raw mut abandoned) };
        assert_eq!((status, abandoned), (VE_STATUS_OK, expected));
    }
    let removal = begin(coordinator, VE_MODELS_OPERATION_REMOVE);
    assert_eq!(removal.wait_for, install.claim);

    assert_eq!(ve_models_finish(coordinator, install.claim), VE_STATUS_OK);
    assert_eq!(
        ve_models_finish(coordinator, install.claim),
        VE_STATUS_STALE_HANDLE
    );
    assert_eq!(ve_models_close(coordinator), VE_STATUS_OK);
}

#[test]
fn closing_refuses_live_claims_and_a_handle_is_never_reused() {
    let coordinator = create();
    let lease = begin(coordinator, VE_MODELS_OPERATION_LEASE);
    assert_eq!(ve_models_close(coordinator), VE_MODELS_STATUS_BUSY);
    assert_eq!(ve_models_finish(coordinator, lease.claim), VE_STATUS_OK);
    assert_eq!(ve_models_close(coordinator), VE_STATUS_OK);
    assert_eq!(ve_models_close(coordinator), VE_STATUS_STALE_HANDLE);
    assert_ne!(create(), coordinator);
    let late = begin(coordinator, VE_MODELS_OPERATION_LEASE);
    assert_eq!(
        (late.status, late.outcome, late.claim),
        (VE_STATUS_STALE_HANDLE, 0, 0)
    );
}

#[test]
fn malformed_requests_are_rejected_without_a_claim() {
    let coordinator = create();
    let root = root();
    let invalid_utf8 = [0xff_u8];
    let valid = || VeModelsKey {
        family: borrowed("pockettts"),
        variant: borrowed("english"),
        root: borrowed(&root),
    };
    let malformed = [
        VeModelsKey {
            family: VeText::ABSENT,
            ..valid()
        },
        VeModelsKey {
            variant: VeText {
                data: ptr::null(),
                ..borrowed("english")
            },
            ..valid()
        },
        VeModelsKey {
            root: VeText {
                count: u64::MAX,
                ..borrowed(&root)
            },
            ..valid()
        },
        VeModelsKey {
            variant: VeText {
                data: invalid_utf8.as_ptr(),
                count: 1,
                present: 1,
                reserved: 0,
            },
            ..valid()
        },
    ];
    for key in &malformed {
        let answer = begin_with(coordinator, VE_MODELS_OPERATION_LEASE, key);
        assert_eq!((answer.status, answer.claim), (VE_STATUS_INVALID_INPUT, 0));
    }
    assert_eq!(begin(coordinator, 0).status, VE_STATUS_INVALID_INPUT);
    assert_eq!(begin(coordinator, 5).status, VE_STATUS_INVALID_INPUT);

    let mut reply = VeModelsReply::EMPTY;
    unsafe {
        assert_eq!(
            ve_models_begin(
                coordinator,
                VE_MODELS_OPERATION_LEASE,
                ptr::null(),
                &raw mut reply
            ),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(
            ve_models_begin(
                coordinator,
                VE_MODELS_OPERATION_LEASE,
                &valid(),
                ptr::null_mut()
            ),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(
            ve_models_leave(coordinator, 1, ptr::null_mut()),
            VE_STATUS_INVALID_INPUT
        );
        assert_eq!(
            ve_models_create(VE_ABI_REVISION, ptr::null_mut()),
            VE_STATUS_INVALID_INPUT
        );
        ve_models_release(ptr::null_mut());
    }
    let mut incompatible = u64::MAX;
    let status = unsafe { ve_models_create(VE_ABI_REVISION + 1, &raw mut incompatible) };
    assert_eq!((status, incompatible), (VE_STATUS_INCOMPATIBLE_ABI, 0));
    assert_eq!(ve_models_close(coordinator), VE_STATUS_OK);
}

#[test]
fn a_panic_poisons_the_coordinator_and_revokes_new_work() {
    let coordinator = create();
    let lease = begin(coordinator, VE_MODELS_OPERATION_LEASE);
    let panicked: Result<(), i32> =
        registry::run(coordinator, |_| panic!("synthetic coordinator panic"));
    assert_eq!(panicked, Err(VE_STATUS_POISONED));
    let refused = begin(coordinator, VE_MODELS_OPERATION_LEASE);
    assert_eq!(
        (refused.status, refused.claim, refused.code),
        (VE_STATUS_POISONED, 0, None)
    );
    assert_eq!(
        ve_models_finish(coordinator, lease.claim),
        VE_STATUS_POISONED
    );
    assert_eq!(ve_models_close(coordinator), VE_STATUS_OK);
}

#[test]
fn header_constants_match_rust() {
    let header: BTreeMap<String, i64> = HEADER
        .lines()
        .filter_map(|line| {
            let mut parts = line.strip_prefix("#define VE_MODELS_")?.split_whitespace();
            let name = parts.next()?;
            let value = parts.next()?.trim_end_matches('u').parse().ok()?;
            Some((format!("VE_MODELS_{name}"), value))
        })
        .collect();
    let rust: BTreeMap<String, i64> = MODELS_CONSTANTS
        .iter()
        .map(|(name, value)| ((*name).to_owned(), *value))
        .collect();
    assert_eq!(header, rust);
}

#[test]
fn header_layouts_match_rust() {
    let header: Vec<&str> = HEADER
        .lines()
        .filter(|line| line.starts_with("VE_LAYOUT("))
        .collect();
    let layout = |name: &str, size: usize, alignment: usize| {
        format!("VE_LAYOUT({name}, {size}, {alignment});")
    };
    assert_eq!(
        header,
        [
            layout(
                "VeModelsKey",
                size_of::<VeModelsKey>(),
                align_of::<VeModelsKey>()
            ),
            layout(
                "VeModelsReply",
                size_of::<VeModelsReply>(),
                align_of::<VeModelsReply>()
            ),
        ]
    );
}
