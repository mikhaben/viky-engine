mod abi;
mod handles;
mod reply;

use std::num::{NonZeroU32, NonZeroUsize};

use viky_audio::{
    ActivationPolicy, Activator, Arbiter, AudioFailure, DeviceId, GraphEpoch, Lease, OwnerId,
    Packet, Reservation, SampleBudget,
};

use crate::abi::{VE_STATUS_INVALID_INPUT, VE_STATUS_OK, VeText};
use crate::decode::{self, InvalidInput};
use crate::{contained, is_usable};
use abi::*;
use handles::Handles;
use reply::{Refusal, Reply, status};

static ARBITERS: Handles<Arbiter> = Handles::new();
static BUDGETS: Handles<SampleBudget> = Handles::new();
static RESERVATIONS: Handles<Reservation> = Handles::new();
static ACTIVATORS: Handles<Activator> = Handles::new();

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_arbiter_create(arbiter: *mut u64) -> i32 {
    unsafe { create(arbiter, || Ok(ARBITERS.insert(Arbiter::new()))) }
}

#[unsafe(no_mangle)]
extern "C" fn ve_arbiter_close(arbiter: u64) -> i32 {
    contained(|| {
        let closed = ARBITERS.remove_when(arbiter, |arbiter| arbiter.live_leases() == 0);
        status(closed.map_err(Refusal::from))
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_acquire(
    arbiter: u64,
    device: VeText,
    owner: u64,
    lease: *mut u64,
    reply: *mut VeAudioReply,
) -> i32 {
    unsafe {
        answer_with_handle(lease, reply, |lease| {
            let device = DeviceId::new(decode::required_text(device)?);
            let acquired =
                ARBITERS.with(arbiter, |arbiter| arbiter.acquire(device, OwnerId(owner)))?;
            lease.write(acquired.map_err(AudioFailure::from)?.generation());
            Ok(Reply::default())
        })
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_rebind(
    arbiter: u64,
    lease: u64,
    activator: u64,
    device: VeText,
    rebound: *mut u64,
    reply: *mut VeAudioReply,
) -> i32 {
    unsafe {
        answer_with_handle(rebound, reply, |rebound| {
            let device = DeviceId::new(decode::required_text(device)?);
            let previous = Lease::from_generation(lease);
            let moved = ARBITERS.with(arbiter, |arbiter| arbiter.rebind(previous, device))??;
            rebound.write(moved.generation());
            if activator != 0 {
                ACTIVATORS.with(activator, |activator| activator.follow(previous, moved))??;
            }
            Ok(Reply::default())
        })
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_pause(
    arbiter: u64,
    lease: u64,
    at_nanoseconds: u64,
    paused: u32,
    reply: *mut VeAudioReply,
) -> i32 {
    unsafe {
        answer(reply, || {
            let paused = decode::flag(paused)?;
            let lease = Lease::from_generation(lease);
            ARBITERS.with(arbiter, |arbiter| {
                arbiter.pause(lease, at_nanoseconds, paused)
            })??;
            Ok(Reply::default())
        })
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_admit(
    arbiter: u64,
    lease: u64,
    activator: u64,
    packet: *const VeAudioPacket,
    reply: *mut VeAudioReply,
) -> i32 {
    unsafe {
        answer(reply, || {
            let raw = decode::record(packet)?;
            let device = decode::required_text(raw.device)?;
            let packet = Packet {
                device: &device,
                epoch: GraphEpoch(raw.graph_epoch),
                start_sample: raw.start_sample,
                captured_at_ns: decode::flag(raw.has_capture_time)?
                    .then_some(raw.captured_at_nanoseconds),
                samples: decode::span(raw.samples.data, raw.samples.count)?,
            };
            let lease = Lease::from_generation(lease);
            ARBITERS.with(arbiter, |arbiter| -> Result<Reply, Refusal> {
                let admitted = arbiter.admit(lease, &packet)?;
                let mut reply = Reply::admitted(&admitted);
                if activator != 0 {
                    let events =
                        ACTIVATORS.with(activator, |activator| activator.feed(&admitted))??;
                    reply.add_events(events);
                }
                Ok(reply)
            })?
        })
    }
}

#[unsafe(no_mangle)]
extern "C" fn ve_audio_revoke(arbiter: u64, lease: u64) -> i32 {
    contained(|| {
        let lease = Lease::from_generation(lease);
        let revoked = ARBITERS.with(arbiter, |arbiter| arbiter.revoke(lease));
        status(revoked.map_err(Refusal::from))
    })
}

#[unsafe(no_mangle)]
extern "C" fn ve_audio_release(arbiter: u64, lease: u64) -> i32 {
    contained(|| {
        let lease = Lease::from_generation(lease);
        let released = ARBITERS.with(arbiter, |arbiter| arbiter.release(lease));
        status(released.map_err(Refusal::from))
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_reply_release(reply: *mut VeAudioReply) {
    contained(|| {
        if is_usable(reply) {
            unsafe { Reply::release(reply.replace(VeAudioReply::EMPTY)) };
        }
        VE_STATUS_OK
    });
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_budget_create(
    parent: u64,
    limit_samples: u64,
    budget: *mut u64,
) -> i32 {
    unsafe {
        create(budget, || {
            let limit = positive(limit_samples)?;
            let created = if parent == 0 {
                SampleBudget::new(limit)
            } else {
                BUDGETS.with(parent, |parent| parent.within(limit))?
            };
            Ok(BUDGETS.insert(created))
        })
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_budget_used(budget: u64, samples: *mut u64) -> i32 {
    unsafe {
        create(samples, || {
            Ok(BUDGETS.with(budget, |budget| budget.used() as u64)?)
        })
    }
}

#[unsafe(no_mangle)]
extern "C" fn ve_audio_budget_close(budget: u64) -> i32 {
    contained(|| status(BUDGETS.remove(budget).map_err(Refusal::from)))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_reserve(
    budget: u64,
    samples: u64,
    reservation: *mut u64,
    reply: *mut VeAudioReply,
) -> i32 {
    unsafe {
        answer_with_handle(reservation, reply, |reservation| {
            let samples = usize::try_from(samples).map_err(|_| InvalidInput)?;
            let reserved = BUDGETS.with(budget, |budget| budget.reserve(samples))?;
            let reserved = reserved.map_err(AudioFailure::from)?;
            reservation.write(RESERVATIONS.insert(reserved));
            Ok(Reply::default())
        })
    }
}

#[unsafe(no_mangle)]
extern "C" fn ve_audio_unreserve(reservation: u64) -> i32 {
    contained(|| status(RESERVATIONS.remove(reservation).map_err(Refusal::from)))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_activator_create(
    budget: u64,
    policy: *const VeAudioActivation,
    activator: *mut u64,
    reply: *mut VeAudioReply,
) -> i32 {
    unsafe {
        answer_with_handle(activator, reply, |activator| {
            let raw = decode::record(policy)?;
            let policy = ActivationPolicy {
                speech_threshold_dbfs: raw.speech_threshold_dbfs,
                window_samples: NonZeroU32::new(raw.window_samples).ok_or(InvalidInput)?,
                attack_samples: raw.attack_samples,
                hangover_samples: raw.hangover_samples,
            };
            let created = if raw.pre_roll_samples == 0 {
                Activator::new(policy)?
            } else {
                let pre_roll = positive(raw.pre_roll_samples)?;
                BUDGETS.with(budget, |budget| {
                    Activator::with_pre_roll(policy, pre_roll, budget)
                })??
            };
            activator.write(ACTIVATORS.insert(created));
            Ok(Reply::default())
        })
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_activator_arm(
    activator: u64,
    lease: u64,
    at_nanoseconds: u64,
    reply: *mut VeAudioReply,
) -> i32 {
    unsafe {
        answer(reply, || {
            let lease = Lease::from_generation(lease);
            ACTIVATORS.with(activator, |activator| activator.arm(lease, at_nanoseconds))??;
            Ok(Reply::default())
        })
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ve_audio_activator_end(
    activator: u64,
    cause: u32,
    reply: *mut VeAudioReply,
) -> i32 {
    unsafe {
        answer(reply, || {
            let end = match cause {
                VE_AUDIO_END_STOPPED => Activator::stop,
                VE_AUDIO_END_DISARMED => Activator::disarm,
                _ => return Err(Refusal::InvalidInput),
            };
            let mut reply = Reply::default();
            reply.add_events(ACTIVATORS.with(activator, end)?);
            Ok(reply)
        })
    }
}

#[unsafe(no_mangle)]
extern "C" fn ve_audio_activator_drained(activator: u64) -> i32 {
    contained(|| {
        let drained = ACTIVATORS.with(activator, |activator| {
            activator.drained();
        });
        status(drained.map_err(Refusal::from))
    })
}

#[unsafe(no_mangle)]
extern "C" fn ve_audio_activator_clear_pre_roll(activator: u64) -> i32 {
    contained(|| {
        let cleared = ACTIVATORS.with(activator, Activator::clear_pre_roll);
        status(cleared.map_err(Refusal::from))
    })
}

#[unsafe(no_mangle)]
extern "C" fn ve_audio_activator_close(activator: u64) -> i32 {
    contained(|| status(ACTIVATORS.remove(activator).map_err(Refusal::from)))
}

unsafe fn create(output: *mut u64, body: impl FnOnce() -> Result<u64, Refusal>) -> i32 {
    contained(|| {
        if !is_usable(output) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { output.write(0) };
        status(body().map(|value| unsafe { output.write(value) }))
    })
}

unsafe fn answer(reply: *mut VeAudioReply, body: impl FnOnce() -> Result<Reply, Refusal>) -> i32 {
    contained(|| {
        if !is_usable(reply) {
            return VE_STATUS_INVALID_INPUT;
        }
        unsafe { reply.write(VeAudioReply::EMPTY) };
        let (status, raw) = match body() {
            Ok(produced) => (VE_STATUS_OK, produced.into_raw()),
            Err(refusal) => (refusal.status(), Reply::refused(&refusal)),
        };
        unsafe { reply.write(raw) };
        status
    })
}

unsafe fn answer_with_handle(
    handle: *mut u64,
    reply: *mut VeAudioReply,
    body: impl FnOnce(*mut u64) -> Result<Reply, Refusal>,
) -> i32 {
    if !is_usable(handle) {
        return VE_STATUS_INVALID_INPUT;
    }
    unsafe {
        handle.write(0);
        answer(reply, || body(handle))
    }
}

fn positive(samples: u64) -> Result<NonZeroUsize, InvalidInput> {
    usize::try_from(samples)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or(InvalidInput)
}

#[cfg(test)]
mod tests;
