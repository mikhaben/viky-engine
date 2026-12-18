use std::collections::BTreeMap;

use crate::failure::ModelFailure;
use crate::key::ModelKey;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Operation {
    Lease,
    Install,
    Remove,
    Unload,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Claim(u64);

impl Claim {
    pub fn from_raw(raw: u64) -> Self {
        Self(raw)
    }

    pub fn raw(self) -> u64 {
        self.0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Grant {
    pub claim: Claim,
    pub joined: bool,
}

#[derive(Debug)]
pub struct Refusal {
    pub failure: ModelFailure,
    pub wait_for: Option<Claim>,
}

impl From<ModelFailure> for Refusal {
    fn from(failure: ModelFailure) -> Self {
        Self {
            failure,
            wait_for: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InstallInterest {
    Wanted,
    Abandoned,
}

#[derive(Debug, Clone, Copy)]
enum Activity {
    Lease,
    Install { subscribers: u64 },
    Remove,
    Unload,
}

#[derive(Debug)]
struct Holding {
    key: ModelKey,
    activity: Activity,
}

enum Obstruction {
    Passing(ModelFailure),
    Lasting(ModelFailure),
}

#[derive(Debug, Default)]
pub struct Residency {
    last_claim: u64,
    holdings: BTreeMap<Claim, Holding>,
}

impl Residency {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_idle(&self) -> bool {
        self.holdings.is_empty()
    }

    pub fn begin(&mut self, operation: Operation, key: ModelKey) -> Result<Grant, Refusal> {
        if operation == Operation::Install
            && let Some(claim) = self.join_install(&key)
        {
            return Ok(Grant {
                claim,
                joined: true,
            });
        }
        self.admit(operation, &key)?;
        self.last_claim += 1;
        let claim = Claim(self.last_claim);
        let activity = match operation {
            Operation::Lease => Activity::Lease,
            Operation::Install => Activity::Install { subscribers: 1 },
            Operation::Remove => Activity::Remove,
            Operation::Unload => Activity::Unload,
        };
        self.holdings.insert(claim, Holding { key, activity });
        Ok(Grant {
            claim,
            joined: false,
        })
    }

    pub fn leave_install(&mut self, claim: Claim) -> Result<InstallInterest, ModelFailure> {
        match self.holdings.get_mut(&claim) {
            Some(Holding {
                activity: Activity::Install { subscribers },
                ..
            }) if *subscribers > 0 => {
                *subscribers -= 1;
                Ok(if *subscribers == 0 {
                    InstallInterest::Abandoned
                } else {
                    InstallInterest::Wanted
                })
            }
            _ => Err(ModelFailure::StaleClaim),
        }
    }

    pub fn finish(&mut self, claim: Claim) -> Result<(), ModelFailure> {
        self.holdings
            .remove(&claim)
            .map(|_| ())
            .ok_or(ModelFailure::StaleClaim)
    }

    fn join_install(&mut self, key: &ModelKey) -> Option<Claim> {
        self.holdings
            .iter_mut()
            .find_map(|(claim, holding)| match &mut holding.activity {
                Activity::Install { subscribers } if *subscribers > 0 && holding.key == *key => {
                    *subscribers += 1;
                    Some(*claim)
                }
                Activity::Install { .. }
                | Activity::Lease
                | Activity::Remove
                | Activity::Unload => None,
            })
    }

    fn admit(&self, operation: Operation, key: &ModelKey) -> Result<(), Refusal> {
        let mut passing = None;
        for (claim, holding) in &self.holdings {
            if !holding.key.shares_files_with(key) {
                continue;
            }
            match holding.obstruction(operation) {
                None => {}
                Some(Obstruction::Passing(failure)) => {
                    passing.get_or_insert(Refusal {
                        failure,
                        wait_for: Some(*claim),
                    });
                }
                Some(Obstruction::Lasting(failure)) => return Err(failure.into()),
            }
        }
        passing.map_or(Ok(()), Err)
    }
}

impl Holding {
    fn obstruction(&self, requested: Operation) -> Option<Obstruction> {
        let variant = self.key.variant().to_owned();
        match (self.activity, requested) {
            (Activity::Lease, Operation::Lease) => None,
            (Activity::Lease, Operation::Install | Operation::Remove | Operation::Unload) => {
                Some(Obstruction::Lasting(ModelFailure::InUse { variant }))
            }
            (Activity::Install { subscribers: 0 }, Operation::Install | Operation::Remove) => {
                Some(Obstruction::Passing(ModelFailure::Installing { variant }))
            }
            (Activity::Install { .. }, Operation::Lease | Operation::Install) => {
                Some(Obstruction::Lasting(ModelFailure::Installing { variant }))
            }
            (Activity::Install { .. }, Operation::Remove | Operation::Unload) => {
                Some(Obstruction::Lasting(ModelFailure::InUse { variant }))
            }
            (Activity::Remove, _) => Some(Obstruction::Lasting(ModelFailure::Removing { variant })),
            (Activity::Unload, _) => {
                Some(Obstruction::Passing(ModelFailure::Unloading { variant }))
            }
        }
    }
}
