use std::error::Error;
use std::fmt;
use std::sync::atomic::{AtomicU64, Ordering};

use crate::failure::AudioFailure;
use crate::intake::{Admitted, GraphEpoch, Intake, Packet};

static NEXT_GENERATION: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DeviceId(String);

impl DeviceId {
    pub fn new(uid: impl Into<String>) -> Self {
        Self(uid.into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for DeviceId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct OwnerId(pub u64);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Lease {
    generation: u64,
}

impl Lease {
    pub fn from_generation(generation: u64) -> Self {
        Self { generation }
    }

    pub fn generation(self) -> u64 {
        self.generation
    }

    fn issue() -> Self {
        Self {
            generation: NEXT_GENERATION.fetch_add(1, Ordering::Relaxed),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Busy {
    pub device: DeviceId,
    pub owner: OwnerId,
}

impl fmt::Display for Busy {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "input {} is held by owner {}", self.device, self.owner.0)
    }
}

impl Error for Busy {}

#[derive(Debug)]
enum Access {
    Open(Intake),
    Revoked,
}

#[derive(Debug)]
struct Holding {
    device: DeviceId,
    owner: OwnerId,
    lease: Lease,
    access: Access,
}

#[derive(Debug, Default)]
pub struct Arbiter {
    holdings: Vec<Holding>,
}

impl Arbiter {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn acquire(&mut self, device: DeviceId, owner: OwnerId) -> Result<Lease, Busy> {
        self.require_free(&device, None)?;
        let lease = Lease::issue();
        self.holdings.push(Holding {
            device,
            owner,
            lease,
            access: Access::Open(Intake::default()),
        });
        Ok(lease)
    }

    pub fn rebind(&mut self, lease: Lease, device: DeviceId) -> Result<Lease, AudioFailure> {
        self.open_intake(lease)?;
        self.require_free(&device, Some(lease))?;
        let holding = self.holding_mut(lease)?;
        if holding.device != device
            && let Access::Open(intake) = &mut holding.access
        {
            intake.retire_current_graph();
        }
        holding.device = device;
        holding.lease = Lease::issue();
        Ok(holding.lease)
    }

    pub fn pause(&mut self, lease: Lease, at_ns: u64, paused: bool) -> Result<(), AudioFailure> {
        self.open_intake(lease)?.set_paused(at_ns, paused)
    }

    pub fn is_paused(&self, lease: Lease) -> Result<bool, AudioFailure> {
        self.holdings
            .iter()
            .find(|holding| holding.lease == lease)
            .and_then(|holding| match &holding.access {
                Access::Open(intake) => Some(intake.is_paused()),
                Access::Revoked => None,
            })
            .ok_or(AudioFailure::StaleLease)
    }

    pub fn retire_graph(&mut self, lease: Lease, epoch: GraphEpoch) -> Result<(), AudioFailure> {
        self.open_intake(lease)?.retire_graph(epoch);
        Ok(())
    }

    pub fn admit<'a>(
        &mut self,
        lease: Lease,
        packet: &Packet<'a>,
    ) -> Result<Admitted<'a>, AudioFailure> {
        let holding = self.holding_mut(lease)?;
        let Access::Open(intake) = &mut holding.access else {
            return Err(AudioFailure::StaleLease);
        };
        intake.require_live_graph(packet.epoch)?;
        if holding.device.as_str() != packet.device {
            return Err(AudioFailure::WrongDevice {
                leased: holding.device.clone(),
                packet: DeviceId::new(packet.device),
            });
        }
        let segments = intake.admit(packet)?;
        Ok(Admitted::new(lease, packet.samples, segments))
    }

    pub fn revoke(&mut self, lease: Lease) {
        if let Ok(holding) = self.holding_mut(lease) {
            holding.access = Access::Revoked;
        }
    }

    pub fn release(&mut self, lease: Lease) {
        self.holdings.retain(|holding| holding.lease != lease);
    }

    pub fn live_leases(&self) -> usize {
        self.holdings.len()
    }

    fn require_free(&self, device: &DeviceId, held_by: Option<Lease>) -> Result<(), Busy> {
        match self
            .holdings
            .iter()
            .find(|holding| holding.device == *device && Some(holding.lease) != held_by)
        {
            Some(holding) => Err(Busy {
                device: holding.device.clone(),
                owner: holding.owner,
            }),
            None => Ok(()),
        }
    }

    fn holding_mut(&mut self, lease: Lease) -> Result<&mut Holding, AudioFailure> {
        self.holdings
            .iter_mut()
            .find(|holding| holding.lease == lease)
            .ok_or(AudioFailure::StaleLease)
    }

    fn open_intake(&mut self, lease: Lease) -> Result<&mut Intake, AudioFailure> {
        match &mut self.holding_mut(lease)?.access {
            Access::Open(intake) => Ok(intake),
            Access::Revoked => Err(AudioFailure::StaleLease),
        }
    }
}
