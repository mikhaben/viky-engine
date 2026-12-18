use crate::failure::Failure;

pub const MAX_ATTEMPTS: u32 = 3;
pub const MAX_RETRY_AFTER_SECONDS: f64 = 60.0;
pub const BACKOFF_SECONDS: [f64; 2] = [5.0, 15.0];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Replay {
    Permitted,
    Forbidden,
}

#[derive(Debug, Clone, PartialEq)]
pub struct AttemptFailure {
    pub failure: Failure,
    pub replay: Replay,
}

impl AttemptFailure {
    pub(crate) fn final_attempt(failure: Failure) -> Self {
        Self {
            failure,
            replay: Replay::Forbidden,
        }
    }

    pub(crate) fn from_reported_failure(failure: Failure) -> Self {
        let replay = match (failure.http_status(), failure.retryable) {
            (Some(429 | 498 | 503), Some(true)) => Replay::Permitted,
            _ => Replay::Forbidden,
        };
        Self { failure, replay }
    }
}

pub fn retry_wait(failed: &AttemptFailure, attempt: u32, jitter: f64) -> Option<f64> {
    if failed.replay == Replay::Forbidden || attempt >= MAX_ATTEMPTS {
        return None;
    }
    let backoff = *BACKOFF_SECONDS.get(attempt.checked_sub(1)? as usize)?;
    let requested = failed.failure.retry_after_seconds.unwrap_or(0.0);
    let jitter = if jitter.is_finite() {
        jitter.clamp(0.0, 1.0)
    } else {
        0.0
    };
    (requested <= MAX_RETRY_AFTER_SECONDS).then(|| requested.max(backoff) + jitter)
}

pub fn ends_take(failure: &Failure) -> bool {
    match failure.http_status() {
        Some(401 | 403) => true,
        Some(429) => failure.retryable == Some(false),
        _ => false,
    }
}
