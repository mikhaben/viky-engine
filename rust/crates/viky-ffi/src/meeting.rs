mod abi;
mod decode;
mod encode;
mod registry;

use viky_meeting::{Call, Grid, Input, MeetingSession, Transcript};

use crate::abi::{
    VE_ABI_REVISION, VE_STATUS_INCOMPATIBLE_ABI, VE_STATUS_INVALID_INPUT, VE_STATUS_OK,
    VE_STATUS_POLICY_REJECTED,
};
use crate::decode::InvalidInput;
use crate::{contained, is_usable};
use abi::{
    VeMeetingBatch, VeMeetingConfig, VeMeetingInput, VeMeetingPass, VeMeetingTranscriptInput,
};
use decode::{Step, TranscriptStep};
use encode::OwnedBatch;
use registry::{GuardedSlot, MEETINGS, MeetingSlot, PASSES, Refusal, TRANSCRIPTS};

#[unsafe(no_mangle)]
extern "C" fn ve_meeting_grid_seconds() -> f64 {
    Grid::DELIVERY.seconds()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_meeting_create(
    config: *const VeMeetingConfig,
    meeting: *mut u64,
    batch: *mut VeMeetingBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(meeting) || !is_usable(config) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe {
            batch.write(VeMeetingBatch::EMPTY);
            meeting.write(0);
        }
        if unsafe { (&raw const (*config).abi_revision).read() } != VE_ABI_REVISION {
            return VE_STATUS_INCOMPATIBLE_ABI;
        }
        let Ok(config) = decode::config(unsafe { &*config }) else {
            return VE_STATUS_INVALID_INPUT;
        };
        match MeetingSession::new(config) {
            Ok(session) => {
                unsafe { meeting.write(MEETINGS.insert(MeetingSlot::new(session))) };
                VE_STATUS_OK
            }
            Err(failure) => {
                let rejection = registry::rejection(Call::Start, failure);
                unsafe { batch.write(rejection.into_raw()) };
                VE_STATUS_POLICY_REJECTED
            }
        }
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_meeting_step(
    meeting: u64,
    input: *const VeMeetingInput,
    batch: *mut VeMeetingBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(input) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { batch.write(VeMeetingBatch::EMPTY) };
        let (status, produced) = MEETINGS.run(meeting, |slot| {
            slot.run(|session| {
                let Step { now_seconds, input } = unsafe { decode::step(&*input) }?;
                let call = if matches!(input, Input::Replay(_)) {
                    Call::Replay
                } else {
                    Call::Start
                };
                session
                    .step(now_seconds, input)
                    .map_err(|failure| Refusal::Rejected { call, failure })
            })
        });
        unsafe { batch.write(produced.into_raw()) };
        status
    })
}

#[unsafe(no_mangle)]
extern "C" fn ve_meeting_close(meeting: u64) -> i32 {
    contained(|| MEETINGS.remove(meeting))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_meeting_transcript_create(
    abi_revision: u32,
    grid_seconds: f64,
    transcript: *mut u64,
) -> i32 {
    contained(|| {
        if !is_usable(transcript) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { transcript.write(0) };
        if abi_revision != VE_ABI_REVISION {
            return VE_STATUS_INCOMPATIBLE_ABI;
        }
        let Some(grid) = Grid::new(grid_seconds) else {
            return VE_STATUS_POLICY_REJECTED;
        };
        let slot = GuardedSlot::new(Transcript::new(grid));
        unsafe { transcript.write(TRANSCRIPTS.insert(slot)) };
        VE_STATUS_OK
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_meeting_transcript_apply(
    transcript: u64,
    input: *const VeMeetingTranscriptInput,
    batch: *mut VeMeetingBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(input) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { batch.write(VeMeetingBatch::EMPTY) };
        let (status, produced) = TRANSCRIPTS.run(transcript, |slot| {
            slot.run(|transcript| {
                match unsafe { decode::transcript_step(&*input) }? {
                    TranscriptStep::Add { raw, windows } => {
                        for segment in raw {
                            transcript.add_raw(segment);
                        }
                        for window in windows {
                            transcript.add_window(window);
                        }
                    }
                    TranscriptStep::Rename { from, to } => transcript.rename_speaker(&from, &to),
                }
                Ok::<_, InvalidInput>(OwnedBatch::segments(transcript.merged()))
            })
        });
        unsafe { batch.write(produced.into_raw()) };
        status
    })
}

#[unsafe(no_mangle)]
extern "C" fn ve_meeting_transcript_close(transcript: u64) -> i32 {
    contained(|| TRANSCRIPTS.remove(transcript))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_meeting_pass_create(
    request: *const VeMeetingPass,
    pass: *mut u64,
    batch: *mut VeMeetingBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(pass) || !is_usable(request) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe {
            batch.write(VeMeetingBatch::EMPTY);
            pass.write(0);
        }
        if unsafe { (&raw const (*request).abi_revision).read() } != VE_ABI_REVISION {
            return VE_STATUS_INCOMPATIBLE_ABI;
        }
        let Ok(mut created) = (unsafe { decode::pass(&*request) }) else {
            return VE_STATUS_INVALID_INPUT;
        };
        let opening = OwnedBatch::pass_effects(created.begin());
        unsafe {
            pass.write(PASSES.insert(GuardedSlot::new(created)));
            batch.write(opening.into_raw());
        }
        VE_STATUS_OK
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_meeting_pass_step(
    pass: u64,
    input: *const VeMeetingInput,
    batch: *mut VeMeetingBatch,
) -> i32 {
    contained(|| {
        if !is_usable(batch) || !is_usable(input) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { batch.write(VeMeetingBatch::EMPTY) };
        let (status, produced) = PASSES.run(pass, |slot| {
            slot.run(|pass| {
                let completion = unsafe { decode::completion(&*input) }?;
                Ok(OwnedBatch::pass_effects(pass.complete(completion)))
            })
        });
        unsafe { batch.write(produced.into_raw()) };
        status
    })
}

#[unsafe(no_mangle)]
extern "C" fn ve_meeting_pass_close(pass: u64) -> i32 {
    contained(|| PASSES.remove(pass))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_meeting_release(batch: *mut VeMeetingBatch) {
    contained(|| {
        if is_usable(batch) {
            unsafe { OwnedBatch::release(batch.replace(VeMeetingBatch::EMPTY)) };
        }
        VE_STATUS_OK
    });
}

#[cfg(test)]
mod tests;
