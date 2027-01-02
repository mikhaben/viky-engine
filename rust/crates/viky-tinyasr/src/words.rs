use tinyasr::{Event, Word};
use viky_stt::{TimedWord, Transcript, TranscriptState};

pub(crate) fn silence() -> Transcript {
    transcript(TranscriptState::Final, None, String::new(), Vec::new())
}

pub(crate) fn transcript(
    state: TranscriptState,
    language: Option<&str>,
    text: String,
    words: Vec<TimedWord>,
) -> Transcript {
    Transcript {
        text,
        state,
        language: language.map(str::to_owned),
        confidence: None,
        words: (!words.is_empty()).then_some(words),
        segments: None,
    }
}

pub(crate) fn append(
    text: &mut String,
    timings: &mut Vec<TimedWord>,
    words: impl IntoIterator<Item = Word>,
    origin_seconds: f64,
) {
    for word in words {
        if !text.is_empty() && !word.join {
            text.push(' ');
        }
        text.push_str(&word.text);
        timings.push(TimedWord {
            text: word.text,
            start_seconds: origin_seconds + f64::from(word.start),
            end_seconds: origin_seconds + f64::from(word.end),
        });
    }
}

pub(crate) struct Draft {
    language: String,
    origin_seconds: f64,
    committed: Vec<Word>,
    provisional: Vec<Word>,
    shown: Option<Transcript>,
}

impl Draft {
    pub(crate) fn new(language: &str, origin_seconds: f64) -> Self {
        Self {
            language: language.to_owned(),
            origin_seconds,
            committed: Vec::new(),
            provisional: Vec::new(),
            shown: None,
        }
    }

    pub(crate) fn fold(&mut self, events: Vec<Event>) {
        for event in events {
            match event {
                Event::Commit(words) => {
                    self.committed.extend(words);
                    self.provisional.clear();
                }
                Event::Replace(words) => {
                    self.committed = words;
                    self.provisional.clear();
                }
                Event::Partial { mut open, tail } => {
                    open.extend(tail);
                    self.provisional = open;
                }
                Event::Eou { .. } => {}
            }
        }
    }

    pub(crate) fn changed(&mut self) -> Option<Transcript> {
        let visible = self.render(TranscriptState::Preview);
        let unchanged = match &self.shown {
            Some(shown) => *shown == visible,
            None => visible.text.is_empty(),
        };
        if unchanged {
            return None;
        }
        self.shown = Some(visible.clone());
        Some(visible)
    }

    pub(crate) fn finish(mut self) -> Transcript {
        self.provisional.clear();
        self.render(TranscriptState::Final)
    }

    fn render(&self, state: TranscriptState) -> Transcript {
        let mut text = String::new();
        let mut timings = Vec::with_capacity(self.committed.len() + self.provisional.len());
        let words = self.committed.iter().chain(&self.provisional).cloned();
        append(&mut text, &mut timings, words, self.origin_seconds);
        transcript(state, Some(&self.language), text, timings)
    }
}
