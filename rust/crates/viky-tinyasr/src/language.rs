use viky_stt::Failure;

use crate::catalog::Pack;
use crate::failure::{LANGUAGE_UNSUPPORTED, detection_failed};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Choice {
    pub(crate) pack: &'static Pack,
    pub(crate) language: &'static str,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Route {
    Fixed(Choice),
    Detect(Candidates),
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Candidates(Vec<Choice>);

impl Route {
    pub(crate) fn new(packs: &[&'static Pack], hint: Option<&str>) -> Result<Self, Failure> {
        let candidates = Candidates::of(packs);
        match hint.map(str::trim).filter(|hint| !hint.is_empty()) {
            Some(hint) => candidates.named(hint).map(Self::Fixed).ok_or_else(|| {
                let codes = candidates.codes().join(", ");
                Failure::new(
                    LANGUAGE_UNSUPPORTED,
                    format!(
                        "TinyASR cannot recognize {hint} with these packs; choose one of: {codes}"
                    ),
                )
            }),
            None => Ok(match candidates.0.as_slice() {
                [only] => Self::Fixed(*only),
                _ => Self::Detect(candidates),
            }),
        }
    }
}

impl Candidates {
    fn of(packs: &[&'static Pack]) -> Self {
        let mut choices: Vec<Choice> = Vec::new();
        for pack in packs {
            for language in pack.languages {
                if !choices
                    .iter()
                    .any(|known| normalized(known.language) == normalized(language))
                {
                    choices.push(Choice { pack, language });
                }
            }
        }
        Self(choices)
    }

    pub(crate) fn codes(&self) -> Vec<&'static str> {
        self.0.iter().map(|choice| choice.language).collect()
    }

    pub(crate) fn detected(&self, language: &str) -> Result<Choice, Failure> {
        self.exact(language)
            .or_else(|| self.sharing_base(language))
            .ok_or_else(detection_failed)
    }

    fn named(&self, hint: &str) -> Option<Choice> {
        self.exact(hint).or_else(|| {
            let is_plain = normalized(hint) == base(hint);
            is_plain.then(|| self.sharing_base(hint)).flatten()
        })
    }

    fn exact(&self, code: &str) -> Option<Choice> {
        let code = normalized(code);
        self.find(|language| normalized(language) == code)
    }

    fn sharing_base(&self, code: &str) -> Option<Choice> {
        let code = base(code);
        self.find(|language| base(language) == code)
    }

    fn find(&self, matches: impl Fn(&str) -> bool) -> Option<Choice> {
        self.0
            .iter()
            .copied()
            .find(|choice| matches(choice.language))
    }
}

fn normalized(code: &str) -> String {
    code.trim().replace('_', "-").to_lowercase()
}

fn base(code: &str) -> String {
    let mut code = normalized(code);
    if let Some(end) = code.find('-') {
        code.truncate(end);
    }
    code
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::pack;

    fn packs(ids: &[&str]) -> Vec<&'static Pack> {
        ids.iter()
            .map(|id| pack(id).expect("a catalogue pack"))
            .collect()
    }

    fn fixed(ids: &[&str], hint: &str) -> (&'static str, &'static str) {
        match Route::new(&packs(ids), Some(hint)).expect("a supported hint") {
            Route::Fixed(choice) => (choice.pack.id, choice.language),
            Route::Detect(_) => panic!("{hint} should not need detection"),
        }
    }

    #[test]
    fn an_explicit_code_prefers_an_exact_match_over_host_order() {
        assert_eq!(fixed(&["zh", "en-ru-uk", "fr-de"], "FR"), ("fr-de", "fr"));
        assert_eq!(
            fixed(&["bg-sr-hr-bs-sl-mk"], "sr-Latn"),
            ("bg-sr-hr-bs-sl-mk", "sr_latn")
        );
        assert_eq!(fixed(&["zh"], "zh"), ("zh", "zh-Hans"));
        assert_eq!(fixed(&["zh"], " zh_hant "), ("zh", "zh-Hant"));
    }

    #[test]
    fn the_first_listed_pack_wins_a_shared_language() {
        assert_eq!(fixed(&["en-fa", "en-ru-uk"], "en"), ("en-fa", "en"));
        assert_eq!(fixed(&["en-ru-uk", "en-fa"], "en"), ("en-ru-uk", "en"));
        let Route::Detect(candidates) = Route::new(&packs(&["en-ru-uk", "en-fa"]), None).unwrap()
        else {
            panic!("several languages need detection");
        };
        assert_eq!(candidates.codes(), ["en", "ru", "uk", "fa"]);
        assert_eq!(candidates.detected("fa").unwrap().pack.id, "en-fa");
        assert_eq!(candidates.detected("en").unwrap().pack.id, "en-ru-uk");
    }

    #[test]
    fn an_unknown_explicit_language_never_falls_back_to_detection() {
        for hint in ["de", "en-GB", "xx"] {
            let failure = Route::new(&packs(&["en-ru-uk"]), Some(hint)).unwrap_err();
            assert_eq!(failure.code, LANGUAGE_UNSUPPORTED);
            assert!(
                failure.message.contains(hint) && failure.message.contains("en, ru, uk"),
                "{}",
                failure.message
            );
        }
    }

    #[test]
    fn a_blank_hint_is_automatic_and_one_candidate_is_fixed() {
        assert!(matches!(
            Route::new(&packs(&["en-ru-uk"]), Some(" ")).unwrap(),
            Route::Detect(_)
        ));
        assert!(matches!(
            Route::new(&packs(&["el"]), None).unwrap(),
            Route::Fixed(choice) if choice.language == "el"
        ));
    }
}
