use std::path::Path;

use tinyasr::{Models, lid};
use viky_stt::{Failure, Transcript};

use crate::failure::check_cancelled;
use crate::words::silence;
use crate::{files, finished};

pub struct Runtime {
    models: Models,
    language_id: lid::Model,
}

impl Runtime {
    pub fn load(path: &Path) -> Result<Self, Failure> {
        let directory = path.parent().ok_or_else(|| {
            Failure::new(
                "model-path-invalid",
                "TinyASR needs a model file within a pack folder",
            )
        })?;
        let vad = files::voice_activity(directory)?;
        Ok(Self {
            models: files::models(path, &vad)?,
            language_id: files::detector(directory, &vad)?,
        })
    }

    pub fn decode(
        &self,
        pcm: &[f32],
        language: Option<&str>,
        candidates: &[&str],
        context: &str,
        terms: &[&str],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure> {
        check_cancelled(cancelled)?;
        let detected;
        let language = match (language, candidates) {
            (Some(language), _) => language,
            (None, [only]) => only,
            (None, _) => {
                let Some(language) =
                    finished::identify(&self.language_id, pcm, candidates, cancelled)?
                else {
                    return Ok(silence());
                };
                detected = language;
                &detected
            }
        };
        finished::decode(&self.models, language, context, terms, pcm, cancelled)
    }
}
