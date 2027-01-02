use std::collections::VecDeque;
use std::error::Error;
use std::fmt;
use std::num::NonZeroUsize;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::{Builder, JoinHandle};

use crate::engine::{LiveSttEngine, LiveTake, Pcm};
use crate::failure::{Failure, code};
use crate::hints::HintsSnapshot;
use crate::transcript::{LOCAL_SAMPLE_RATE, Transcript};

const RATE_HZ: u32 = LOCAL_SAMPLE_RATE as u32;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushRefusal {
    Full {
        limit: usize,
        used: usize,
        requested: usize,
    },
    TooLarge {
        limit: usize,
        requested: usize,
    },
    Closed,
}

impl fmt::Display for PushRefusal {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Full {
                limit,
                used,
                requested,
            } => write!(
                formatter,
                "max_samples={limit}, used_samples={used}, requested_samples={requested}"
            ),
            Self::TooLarge { limit, requested } => write!(
                formatter,
                "requested_samples={requested} can never fit max_samples={limit}; split the buffer"
            ),
            Self::Closed => formatter.write_str("this live take no longer accepts audio"),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct PushRejected {
    pub samples: Vec<f32>,
    pub refusal: PushRefusal,
}

impl fmt::Display for PushRejected {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.refusal.fmt(formatter)
    }
}

impl Error for PushRejected {}

#[derive(Debug)]
pub struct LiveWorker {
    shared: Arc<Shared>,
    worker: Option<JoinHandle<Result<Transcript, Failure>>>,
}

#[derive(Debug, Clone)]
pub struct CancelToken(Arc<Shared>);

#[derive(Debug)]
struct Shared {
    limit: usize,
    cancelled: AtomicBool,
    state: Mutex<State>,
    wake: Condvar,
}

#[derive(Debug, Default)]
struct State {
    queue: VecDeque<Vec<f32>>,
    used: usize,
    closed: bool,
    preview: Option<Transcript>,
}

impl LiveWorker {
    pub fn spawn<Engine>(
        engine: Arc<Engine>,
        hints: HintsSnapshot,
        max_samples: NonZeroUsize,
    ) -> Result<Self, Failure>
    where
        Engine: LiveSttEngine + Send + Sync + 'static,
    {
        let shared = Arc::new(Shared {
            limit: max_samples.get(),
            cancelled: AtomicBool::new(false),
            state: Mutex::default(),
            wake: Condvar::new(),
        });
        let queue = Arc::clone(&shared);
        let worker = Builder::new()
            .name("viky-live-stt".to_owned())
            .spawn(move || {
                let _closed = CloseOnExit(&queue);
                let mut take = QueuedTake {
                    shared: &queue,
                    current: Vec::new(),
                };
                engine.live(&mut take, hints, &|| queue.is_cancelled())
            })
            .map_err(|error| {
                Failure::new(
                    code::LIVE_WORKER_FAILED,
                    "The live recognition worker could not start",
                )
                .with_underlying(Some(error.to_string()))
            })?;
        Ok(Self {
            shared,
            worker: Some(worker),
        })
    }

    pub fn try_push(&self, samples: Vec<f32>) -> Result<(), PushRejected> {
        let limit = self.shared.limit;
        let requested = samples.len();
        let mut state = self.shared.lock();
        let refusal = if state.closed {
            PushRefusal::Closed
        } else if requested > limit {
            PushRefusal::TooLarge { limit, requested }
        } else if requested > limit - state.used {
            PushRefusal::Full {
                limit,
                used: state.used,
                requested,
            }
        } else {
            state.used += requested;
            state.queue.push_back(samples);
            self.shared.wake.notify_all();
            return Ok(());
        };
        drop(state);
        Err(PushRejected { samples, refusal })
    }

    pub fn take_preview(&self) -> Option<Transcript> {
        self.shared.lock().preview.take()
    }

    pub fn cancel_token(&self) -> CancelToken {
        CancelToken(Arc::clone(&self.shared))
    }

    pub fn finish(mut self) -> Result<Transcript, Failure> {
        self.shared.close();
        let result = self.join();
        if self.shared.is_cancelled() {
            return Err(cancelled());
        }
        result
    }

    fn join(&mut self) -> Result<Transcript, Failure> {
        let Some(worker) = self.worker.take() else {
            return Err(cancelled());
        };
        worker.join().unwrap_or_else(|_| {
            Err(Failure::new(
                code::LIVE_WORKER_FAILED,
                "The live recognition worker stopped unexpectedly",
            ))
        })
    }
}

impl Drop for LiveWorker {
    fn drop(&mut self) {
        if self.worker.is_some() {
            self.shared.cancel();
            let _ = self.join();
        }
    }
}

impl CancelToken {
    pub fn cancel(&self) {
        self.0.cancel();
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.is_cancelled()
    }
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }

    fn close(&self) {
        self.lock().closed = true;
        self.wake.notify_all();
    }

    fn cancel(&self) {
        let mut state = self.lock();
        self.cancelled.store(true, Ordering::Release);
        state.closed = true;
        state.queue.clear();
        state.preview = None;
        self.wake.notify_all();
    }
}

struct CloseOnExit<'a>(&'a Shared);

impl Drop for CloseOnExit<'_> {
    fn drop(&mut self) {
        self.0.close();
    }
}

struct QueuedTake<'a> {
    shared: &'a Shared,
    current: Vec<f32>,
}

impl LiveTake for QueuedTake<'_> {
    fn next(&mut self) -> Result<Option<Pcm<'_>>, Failure> {
        let mut state = self.shared.lock();
        state.used -= std::mem::take(&mut self.current).len();
        loop {
            if self.shared.is_cancelled() {
                return Err(cancelled());
            }
            if let Some(samples) = state.queue.pop_front() {
                self.current = samples;
                return Ok(Some(Pcm {
                    mono: &self.current,
                    rate_hz: RATE_HZ,
                }));
            }
            if state.closed {
                return Ok(None);
            }
            state = self
                .shared
                .wake
                .wait(state)
                .unwrap_or_else(PoisonError::into_inner);
        }
    }

    fn update(&mut self, visible: Transcript) -> Result<(), Failure> {
        let mut state = self.shared.lock();
        if self.shared.is_cancelled() {
            return Err(cancelled());
        }
        state.preview = Some(visible);
        Ok(())
    }
}

fn cancelled() -> Failure {
    Failure::new(code::CANCELLED, "This live take was cancelled")
}
