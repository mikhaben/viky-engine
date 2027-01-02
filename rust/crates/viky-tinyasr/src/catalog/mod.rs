#[rustfmt::skip]
mod generated;

#[derive(Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct Artifact {
    pub file: &'static str,
    pub bytes: u64,
    pub sha256: &'static str,
}

#[derive(Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct Pack {
    pub id: &'static str,
    pub name: &'static str,
    pub languages: &'static [&'static str],
    pub model: Artifact,
}

pub(crate) static VOICE_ACTIVITY: &Artifact = &generated::VOICE_ACTIVITY;
pub(crate) static LANGUAGE_ID: &Artifact = &generated::LANGUAGE_ID;

pub fn catalog() -> &'static [Pack] {
    generated::PACKS
}

pub fn pack(id: &str) -> Option<&'static Pack> {
    catalog().iter().find(|pack| pack.id == id)
}

impl Pack {
    pub fn artifacts(&'static self) -> [&'static Artifact; 3] {
        [&self.model, VOICE_ACTIVITY, LANGUAGE_ID]
    }

    pub fn download_bytes(&'static self) -> u64 {
        self.artifacts().iter().map(|artifact| artifact.bytes).sum()
    }
}

impl Artifact {
    pub fn url(&self) -> String {
        format!(
            "https://huggingface.co/{}/resolve/{}/models/{}",
            generated::REPOSITORY,
            generated::REVISION,
            self.file
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_generated_table_keeps_the_published_packs() {
        assert_eq!(catalog().len(), 38);
        let first = &catalog()[0];
        assert_eq!(first.id, "en-ru-uk");
        assert_eq!(first.languages, ["en", "ru", "uk"]);
        assert_eq!(first.download_bytes(), 33_400_935 + 1_936_861 + 3_877_996);
        assert_eq!(
            first.model.url(),
            "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\
             0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models/en-ru-uk.tzf.gz"
        );
        assert_eq!(pack("fr-de").unwrap().languages, ["fr", "de"]);
        assert_eq!(pack("missing"), None);
    }
}
