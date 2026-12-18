use std::num::NonZeroUsize;

use crate::failure::{Failure, FailureModule, code};

const LONGEST_LEVEL_INTERVAL_SECONDS: f64 = 86_400.0;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SpeechPolicy {
    pub(crate) queue_limit: NonZeroUsize,
    pub(crate) level_interval_seconds: f64,
}

impl SpeechPolicy {
    pub fn new(queue_limit: i64, level_interval_seconds: f64) -> Result<Self, Failure> {
        let Some(queue_limit) = usize::try_from(queue_limit)
            .ok()
            .and_then(NonZeroUsize::new)
        else {
            return Err(rejection(format!(
                "speech policy rejected: speechQueueLimit={queue_limit}, allowed >= 1"
            )));
        };
        if !(0.0..=LONGEST_LEVEL_INTERVAL_SECONDS).contains(&level_interval_seconds) {
            return Err(rejection(format!(
                "speech policy rejected: levelEventInterval={level_interval_seconds:?}, \
                 allowed 0...86400 finite seconds"
            )));
        }
        Ok(Self {
            queue_limit,
            level_interval_seconds,
        })
    }
}

fn rejection(message: String) -> Failure {
    Failure::recoverable(FailureModule::Session, code::INVALID_VALUE, message)
}
