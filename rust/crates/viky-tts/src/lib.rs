#![forbid(unsafe_code)]

mod base64;
mod cloud;
#[cfg(feature = "core")]
mod core_conversions;
mod failure;
mod google;
mod json;
mod ledger;
mod policy;
mod queue;
mod run;
mod text;

pub use cloud::{
    CloudProvider, CloudSelection, CredentialHeader, SynthesisCall, SynthesizedAudio, plan,
    read_audio,
};
pub use failure::{Failure, FailureKind, FailureModule, code};
pub use ledger::SpeechLedger;
pub use policy::SpeechPolicy;
pub use queue::{Input, InputKind, SpeakMode, SpeechQueue, SpeechRequest};
pub use run::{
    AdapterId, AfterFlush, Effect, EndReason, HostTime, RequestId, RunEvent, RunId, SpeechEvent,
    SpeechTiming,
};
