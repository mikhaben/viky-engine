#![forbid(unsafe_code)]

mod activation;
mod budget;
mod clock;
mod failure;
mod intake;
mod lease;
mod pre_roll;

pub use activation::{ActivationEvent, ActivationPhase, ActivationPolicy, Activator, EndCause};
pub use budget::{AudioQueue, Next, Overflow, PushFailure, Reservation, SampleBudget};
pub use clock::{NANOS_PER_SAMPLE, SAMPLE_RATE_HZ};
pub use failure::AudioFailure;
pub use intake::{Admitted, Clip, Gap, GraphEpoch, Packet, Segment};
pub use lease::{Arbiter, Busy, DeviceId, Lease, OwnerId};
