use std::collections::VecDeque;
use std::error::Error;
use std::fmt;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use crate::intake::{Clip, Segment};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Overflow {
    pub limit: usize,
    pub used: usize,
    pub requested: usize,
}

impl fmt::Display for Overflow {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "max_buffered_samples={}, buffered_samples={}, asked_samples={}",
            self.limit, self.used, self.requested
        )
    }
}

impl Error for Overflow {}

#[derive(Debug)]
struct Account {
    limit: usize,
    used: AtomicUsize,
    parent: Option<SampleBudget>,
}

#[derive(Debug, Clone)]
pub struct SampleBudget {
    account: Arc<Account>,
}

impl SampleBudget {
    pub fn new(limit: NonZeroUsize) -> Self {
        Self::opened(limit, None)
    }

    pub fn within(&self, limit: NonZeroUsize) -> Self {
        Self::opened(limit, Some(self.clone()))
    }

    pub fn limit(&self) -> usize {
        self.account.limit
    }

    pub fn used(&self) -> usize {
        self.account.used.load(Ordering::Acquire)
    }

    pub fn reserve(&self, samples: usize) -> Result<Reservation, Overflow> {
        let parent = match &self.account.parent {
            Some(parent) => Some(Box::new(parent.reserve(samples)?)),
            None => None,
        };
        let mut used = self.account.used.load(Ordering::Acquire);
        loop {
            let total = used
                .checked_add(samples)
                .filter(|total| *total <= self.account.limit)
                .ok_or(Overflow {
                    limit: self.account.limit,
                    used,
                    requested: samples,
                })?;
            match self.account.used.compare_exchange_weak(
                used,
                total,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(current) => used = current,
            }
        }
        Ok(Reservation {
            account: Arc::clone(&self.account),
            samples,
            _parent: parent,
        })
    }

    fn opened(limit: NonZeroUsize, parent: Option<SampleBudget>) -> Self {
        Self {
            account: Arc::new(Account {
                limit: limit.get(),
                used: AtomicUsize::new(0),
                parent,
            }),
        }
    }
}

#[derive(Debug)]
#[must_use = "dropping a reservation returns its samples to the budget"]
pub struct Reservation {
    account: Arc<Account>,
    samples: usize,
    _parent: Option<Box<Reservation>>,
}

impl Reservation {
    pub fn samples(&self) -> usize {
        self.samples
    }
}

impl Drop for Reservation {
    fn drop(&mut self) {
        self.account.used.fetch_sub(self.samples, Ordering::AcqRel);
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PushFailure {
    Closed,
    Overflow(Overflow),
}

impl fmt::Display for PushFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Closed => f.write_str("the audio queue is closed"),
            Self::Overflow(overflow) => overflow.fmt(f),
        }
    }
}

impl Error for PushFailure {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Closed => None,
            Self::Overflow(overflow) => Some(overflow),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Next<End> {
    Audio(Clip),
    Ended(End),
    Empty,
}

#[derive(Debug)]
pub struct AudioQueue<End> {
    budget: SampleBudget,
    clips: VecDeque<(Clip, Reservation)>,
    end: Option<End>,
}

impl<End: Clone> AudioQueue<End> {
    pub fn new(budget: SampleBudget) -> Self {
        Self {
            budget,
            clips: VecDeque::new(),
            end: None,
        }
    }

    pub fn push(&mut self, segment: &Segment, samples: &[f32]) -> Result<(), PushFailure> {
        if self.end.is_some() {
            return Err(PushFailure::Closed);
        }
        let reservation = self
            .budget
            .reserve(samples.len())
            .map_err(PushFailure::Overflow)?;
        let clip = Clip {
            start_sample: segment.start_sample,
            samples: samples.to_vec(),
            gap: segment.gap,
        };
        self.clips.push_back((clip, reservation));
        Ok(())
    }

    pub fn close(&mut self, end: End) {
        if self.end.is_none() {
            self.end = Some(end);
        }
    }

    pub fn discard(&mut self) {
        self.clips.clear();
    }

    pub fn pop(&mut self) -> Next<End> {
        match (self.clips.pop_front(), &self.end) {
            (Some((clip, _reservation)), _) => Next::Audio(clip),
            (None, Some(end)) => Next::Ended(end.clone()),
            (None, None) => Next::Empty,
        }
    }
}
