use viky_core::{FailureKind, ModuleKind};

use super::*;
use crate::decode;

#[derive(Default)]
struct Replied {
    transcripts: usize,
    failure: Option<EngineFailure>,
}

extern "C" fn record(
    context: *mut c_void,
    transcript: *const VeTranscript,
    failure: *const VeFailure,
) {
    let replied = unsafe { &mut *context.cast::<Replied>() };
    replied.transcripts += usize::from(!transcript.is_null());
    if !failure.is_null() {
        replied.failure = unsafe { decode::failure(failure) }.ok();
    }
}

fn text(value: &str) -> VeText {
    VeText {
        data: value.as_ptr(),
        count: value.len() as u64,
        present: 1,
        reserved: 0,
    }
}

#[test]
fn a_missing_pack_keeps_its_recoverable_recognition_failure() {
    let mut replied = Replied::default();
    let mut handle = u64::MAX;
    let status = unsafe {
        ve_tinyasr_open(
            text("/nonexistent/tinyasr/en-ru-uk.tzf.gz"),
            &raw mut handle,
            (&raw mut replied).cast(),
            Some(record),
        )
    };
    assert_eq!((status, handle), (VE_STATUS_POLICY_REJECTED, 0));
    let failure = replied.failure.unwrap();
    assert_eq!(failure.module, ModuleKind::Stt);
    assert_eq!(failure.kind, FailureKind::Recoverable);
    assert_eq!(failure.code, "stt-model-missing");
    assert_eq!(
        failure.message,
        "TinyASR needs /nonexistent/tinyasr/silero_vad.onnx.gz"
    );
    assert_eq!(replied.transcripts, 0);
}

#[test]
fn a_closed_model_is_stale_and_never_replies() {
    let mut replied = Replied::default();
    let candidates = [text("en")];
    let request = VeTinyASRRequest {
        samples: VeSamples {
            data: ptr::null(),
            count: 0,
        },
        language: text("en"),
        context: text(""),
        candidates: candidates.as_ptr(),
        candidate_count: 1,
        terms: ptr::null(),
        term_count: 0,
    };
    ve_tinyasr_close(u64::MAX);
    let status = unsafe {
        ve_tinyasr_decode(
            u64::MAX,
            &raw const request,
            (&raw mut replied).cast(),
            Some(record),
            None,
        )
    };
    assert_eq!(status, VE_STATUS_STALE_HANDLE);
    assert!(replied.failure.is_none() && replied.transcripts == 0);
}
