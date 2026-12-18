use crate::event::PolicyVerdict;
use crate::failure::{EngineFailure, ModuleKind};

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SessionPolicy {
    pub silence_floor_dbfs: f32,
    pub min_take_seconds: f64,
    pub max_take_seconds: f64,
    pub stt_timeout_seconds: f64,
    pub stt_timeout_audio_span_seconds: f64,
    pub level_event_interval: f64,
    pub speech_queue_limit: i64,
    pub sanitize_spoken_text: bool,
    pub retain_take_audio: bool,
    pub stall_report_seconds: f64,
}

impl Default for SessionPolicy {
    fn default() -> Self {
        Self {
            silence_floor_dbfs: -45.0,
            min_take_seconds: 0.3,
            max_take_seconds: 300.0,
            stt_timeout_seconds: 120.0,
            stt_timeout_audio_span_seconds: 0.0,
            level_event_interval: 0.2,
            speech_queue_limit: 16,
            sanitize_spoken_text: false,
            retain_take_audio: false,
            stall_report_seconds: 0.0,
        }
    }
}

impl SessionPolicy {
    pub fn validate(&self) -> Result<(), EngineFailure> {
        if self.speech_queue_limit < 1 {
            return Err(rejection(
                "speechQueueLimit",
                self.speech_queue_limit as f64,
                ">= 1",
            ));
        }

        let durations = [
            ("minTakeSeconds", self.min_take_seconds),
            ("maxTakeSeconds", self.max_take_seconds),
            ("sttTimeoutSeconds", self.stt_timeout_seconds),
            (
                "sttTimeoutAudioSpanSeconds",
                self.stt_timeout_audio_span_seconds,
            ),
            ("levelEventInterval", self.level_event_interval),
            ("stallReportSeconds", self.stall_report_seconds),
        ];
        for (name, value) in durations {
            if !(0.0..=86_400.0).contains(&value) {
                return Err(rejection(name, value, "0...86400 finite seconds"));
            }
        }

        let floor = f64::from(self.silence_floor_dbfs);
        if !floor.is_finite() {
            return Err(rejection("silenceFloorDBFS", floor, "finite dBFS"));
        }
        Ok(())
    }

    pub(crate) fn rejects_take(&self, seconds: f64, peak: f32) -> Option<PolicyVerdict> {
        if seconds < self.min_take_seconds {
            return Some(PolicyVerdict::TooShort {
                seconds,
                minimum: self.min_take_seconds,
            });
        }
        if peak < dbfs_to_linear(self.silence_floor_dbfs) {
            return Some(PolicyVerdict::TooQuiet {
                peak_dbfs: linear_to_dbfs(peak),
                floor_dbfs: f64::from(self.silence_floor_dbfs),
            });
        }
        None
    }

    pub(crate) fn stt_timeout_for(&self, audio_seconds: f64) -> f64 {
        if self.stt_timeout_audio_span_seconds <= 0.0 {
            return self.stt_timeout_seconds;
        }
        let started_spans = (audio_seconds / self.stt_timeout_audio_span_seconds).ceil();
        self.stt_timeout_seconds * started_spans.max(1.0)
    }

    pub(crate) fn stt_timeout_failure(&self, audio_seconds: f64) -> EngineFailure {
        let base = self.stt_timeout_seconds;
        let span = self.stt_timeout_audio_span_seconds;
        let limit = if span > 0.0 {
            format!(
                "{:?}s (sttTimeoutSeconds={base:?} per {span:?} s of audio)",
                self.stt_timeout_for(audio_seconds)
            )
        } else {
            format!("sttTimeoutSeconds={base:?}s")
        };
        EngineFailure::recoverable(
            ModuleKind::Stt,
            "stt-timeout",
            format!(
                "STT exceeded {limit}; raise SessionPolicy.sttTimeoutSeconds or use a faster model"
            ),
        )
    }
}

fn rejection(name: &str, value: f64, allowed: &str) -> EngineFailure {
    EngineFailure::recoverable(
        ModuleKind::Session,
        "invalid-value",
        format!("session.configure rejected: {name}={value:?}, allowed {allowed}"),
    )
}

fn dbfs_to_linear(dbfs: f32) -> f32 {
    10.0_f64.powf(f64::from(dbfs) / 20.0) as f32
}

fn linear_to_dbfs(peak: f32) -> f64 {
    20.0 * f64::from(peak).max(1e-7).log10()
}
