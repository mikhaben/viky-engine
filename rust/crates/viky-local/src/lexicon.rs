use std::collections::HashMap;

use crate::failure::LocalFailure;

const RUNTIME_CHUNK_WORDS: usize = 20;
const STYLE_ROWS: usize = 510;
const MAXIMUM_CHUNK_TOKENS: usize = STYLE_ROWS - 2;

const UNSPOKEN_MARKS: &str = "\"'“”‘’-–—()[]";

#[derive(Debug)]
pub(crate) struct Lexicon {
    tokens_by_word: HashMap<String, usize>,
}

impl Lexicon {
    pub(crate) fn parse(contents: &str) -> Self {
        let tokens_by_word = contents
            .lines()
            .filter(|line| !line.starts_with('#'))
            .filter_map(|line| {
                let (word, phonemes) = line
                    .split_once("||")
                    .or_else(|| line.trim_start().split_once(char::is_whitespace))?;
                let tokens = phonemes.chars().filter(|c| !c.is_whitespace()).count();
                let word = word.trim();
                (!word.is_empty() && tokens > 0).then(|| (word.to_lowercase(), tokens))
            })
            .collect();
        Self { tokens_by_word }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.tokens_by_word.is_empty()
    }

    pub(crate) fn check(&self, text: &str) -> Result<(), LocalFailure> {
        let mut tokens = vec![0];
        let mut unknown = Vec::new();
        for piece in text.split_inclusive(is_break) {
            let word = piece.trim_end_matches(is_break);
            let breaks: usize = piece[word.len()..].chars().map(break_tokens).sum();
            if word.chars().all(|c| UNSPOKEN_MARKS.contains(c)) {
                if let Some(previous) = tokens.last_mut() {
                    *previous += breaks;
                }
            } else if let Some(phonemes) = self.tokens(word) {
                tokens.push(phonemes + breaks);
            } else {
                unknown.push(word.to_owned());
            }
        }
        if !unknown.is_empty() {
            return Err(LocalFailure::WordsNotInLexicon { words: unknown });
        }
        if tokens.len() == 1 {
            return Err(LocalFailure::NothingToSpeak);
        }
        let densest: usize = tokens
            .windows(RUNTIME_CHUNK_WORDS + 1)
            .map(|window| window.iter().sum())
            .max()
            .unwrap_or_else(|| tokens.iter().sum());
        if densest > MAXIMUM_CHUNK_TOKENS {
            return Err(LocalFailure::TextTooDense {
                maximum: MAXIMUM_CHUNK_TOKENS,
                actual: densest,
            });
        }
        Ok(())
    }

    fn tokens(&self, word: &str) -> Option<usize> {
        let word = word.to_lowercase();
        if let Some(tokens) = self.tokens_by_word.get(&word) {
            return Some(*tokens);
        }
        if !word.contains('-') {
            return None;
        }
        word.split('-')
            .filter(|part| !part.is_empty())
            .map(|part| self.tokens_by_word.get(part).copied())
            .sum()
    }
}

fn is_break(c: char) -> bool {
    " \t\n\r,.!?;:，、；：。！？…".contains(c)
}

fn break_tokens(c: char) -> usize {
    if c == '…' { 3 } else { 1 }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lexicon() -> Lexicon {
        Lexicon::parse(
            "# comment\nhello || h ə l oʊ\ntwo t uː\nthirds\tθ ɜː d z\nunused ||\n\nDon't d oʊ n t\n",
        )
    }

    #[test]
    fn text_covered_by_the_lexicon_is_accepted() {
        for text in [
            "Hello, two-thirds!",
            "hello\r\n\ttwo",
            "hello - two … don't",
        ] {
            assert!(lexicon().check(text).is_ok(), "{text:?}");
        }
    }

    #[test]
    fn every_word_the_runtime_would_skip_is_reported() {
        let failure = lexicon()
            .check("Hello 42 (two) two-fourths unused hello\u{a0}two thirds.")
            .unwrap_err();
        let LocalFailure::WordsNotInLexicon { words } = failure else {
            panic!("expected missing words, got {failure:?}");
        };
        assert_eq!(
            words,
            ["42", "(two)", "two-fourths", "unused", "hello\u{a0}two"]
        );
    }

    #[test]
    fn text_without_words_is_refused() {
        for text in ["", " \n", "... — !?", "\"\""] {
            assert!(
                matches!(lexicon().check(text), Err(LocalFailure::NothingToSpeak)),
                "{text:?}"
            );
        }
    }

    #[test]
    fn text_that_would_overflow_the_style_table_is_refused() {
        let boundary = format!("hello{}", ".".repeat(508 - 5));
        assert!(lexicon().check(&boundary).is_ok());
        for text in [format!("{boundary}."), format!("hello{}", " .".repeat(252))] {
            assert!(matches!(
                lexicon().check(&text),
                Err(LocalFailure::TextTooDense {
                    maximum: 508,
                    actual: 509
                })
            ));
        }
    }

    #[test]
    fn long_text_of_ordinary_words_is_accepted() {
        assert!(lexicon().check(&"hello two thirds. ".repeat(500)).is_ok());
    }
}
