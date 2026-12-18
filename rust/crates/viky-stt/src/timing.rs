use std::ops::Range;

use crate::transcript::{NativeWord, TimedWord};

pub(crate) fn timed_words(words: &[NativeWord], offset_seconds: f64) -> Option<Vec<TimedWord>> {
    words
        .iter()
        .filter(|word| !word.text.trim().is_empty())
        .map(|word| {
            let start = word.start_seconds;
            let end = word.end_seconds?;
            (start >= 0.0 && end >= start && end.is_finite()).then(|| TimedWord {
                text: word.text.trim().to_owned(),
                start_seconds: offset_seconds + start,
                end_seconds: offset_seconds + end,
            })
        })
        .collect()
}

pub(crate) fn locate_words(text: &str, words: &[TimedWord]) -> Option<Vec<Range<usize>>> {
    let mut at = 0;
    let mut spans = Vec::with_capacity(words.len());
    for word in words {
        let rest = text[at..].trim_start();
        if !rest.starts_with(&word.text) {
            return None;
        }
        let start = text.len() - rest.len();
        at = start + word.text.len();
        spans.push(start..at);
    }
    text[at..].trim().is_empty().then_some(spans)
}
