use std::collections::{BTreeMap, HashSet};
use std::ops::Range;

use crate::failure::{Failure, code};
use crate::hints::cleaned_terms;
use crate::text::{cluster_count, clusters, is_word_cluster, lowercased};
use crate::timing::locate_words;
use crate::transcript::TimedWord;

pub const MAX_TERMS: usize = 200;

const FUZZY_MIN_CHARACTERS: usize = 4;
const WHOLE_WINDOW_FUZZY_MIN_CHARACTERS: usize = 6;

#[derive(Debug, Clone)]
pub struct VocabularyCorrector {
    terms: Vec<Term>,
    lowered: HashSet<String>,
    longest_window: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Seal {
    pub text: String,
    pub remainder_start: usize,
}

#[derive(Debug, Clone)]
struct Term {
    value: String,
    characters: usize,
    words: usize,
    target: Window,
    target_characters: usize,
    threshold: usize,
}

impl VocabularyCorrector {
    pub fn new(terms: &[String]) -> Result<Self, Failure> {
        let terms = cleaned_terms(terms);
        if terms.len() > MAX_TERMS {
            return Err(Failure::new(
                code::VOCABULARY_TOO_LARGE,
                format!(
                    "vocabulary exceeds max_terms={MAX_TERMS}, asked={}",
                    terms.len()
                ),
            ));
        }
        Ok(Self::prepared(&terms))
    }

    pub fn with_first_terms(terms: &[String]) -> (Self, usize) {
        let terms = cleaned_terms(terms);
        let kept = terms.len().min(MAX_TERMS);
        (Self::prepared(&terms[..kept]), terms.len() - kept)
    }

    fn prepared(terms: &[String]) -> Self {
        let lowered = terms.iter().map(|term| lowercased(term)).collect();
        let mut terms: Vec<Term> = terms.iter().map(|term| Term::new(term)).collect();
        terms.sort_by(|left, right| {
            (right.words, right.characters).cmp(&(left.words, left.characters))
        });
        let longest_window = terms.iter().map(Term::longest_window).max().unwrap_or(1);
        Self {
            terms,
            lowered,
            longest_window,
        }
    }

    pub fn correct(&self, text: &str) -> String {
        let scan = Scan::new(text);
        let edits = self.edits(&scan);
        scan.rewritten(0..text.len(), &edits)
    }

    pub(crate) fn correct_words(&self, text: &str, words: &[TimedWord]) -> Option<Vec<TimedWord>> {
        let spans = locate_words(text, words)?;
        let scan = Scan::new(text);
        let edits = self.edits(&scan);
        let mut corrected = Vec::with_capacity(words.len());
        let mut first = 0;
        while first < words.len() {
            let last = first
                + spans[first..]
                    .iter()
                    .take_while(|span| scan.is_inside_edit(span.end, &edits))
                    .count();
            let heard = &words[first..=last];
            let text = scan.rewritten(spans[first].start..spans[last].end, &edits);
            let pieces: Vec<&str> = text.split_whitespace().collect();
            if pieces.len() == heard.len() {
                corrected.extend(heard.iter().zip(pieces).map(|(word, piece)| TimedWord {
                    text: piece.to_owned(),
                    start_seconds: word.start_seconds,
                    end_seconds: word.end_seconds,
                }));
            } else {
                corrected.push(TimedWord {
                    text,
                    start_seconds: words[first].start_seconds,
                    end_seconds: words[last].end_seconds,
                });
            }
            first = last + 1;
        }
        Some(corrected)
    }

    pub fn seal(&self, text: &str) -> Seal {
        let scan = Scan::new(text);
        let edits = self.edits(&scan);
        let words = scan.words.len();
        let cut = (1..=words).rev().find_map(|cut| {
            let settled = words - cut >= self.longest_window - 1 || scan.isolated_after[cut - 1];
            let divided = edits
                .iter()
                .any(|edit| edit.words.start < cut && cut < edit.words.end);
            if settled && !divided {
                scan.space_after(cut - 1)
            } else {
                None
            }
        });
        match cut {
            Some(end) => {
                let remainder = text[end..].trim_start();
                Seal {
                    text: scan.rewritten(0..end, &edits),
                    remainder_start: text.len() - remainder.len(),
                }
            }
            None => Seal {
                text: String::new(),
                remainder_start: 0,
            },
        }
    }

    fn edits(&self, scan: &Scan<'_>) -> Vec<Edit<'_>> {
        let mut matcher = Matcher {
            scan,
            consumed: vec![false; scan.words.len()],
            edits: Vec::new(),
        };
        let mut rows = BTreeMap::new();
        for term in &self.terms {
            let row = matcher.row(&mut rows, term.words);
            matcher.recase(term, row);
            if term.threshold == 0 {
                continue;
            }
            let row = matcher.row(&mut rows, term.words + 1);
            matcher.fuzzy(term, term.words + 1, row, &self.lowered);
            if term.target_characters >= WHOLE_WINDOW_FUZZY_MIN_CHARACTERS {
                let row = matcher.row(&mut rows, term.words);
                matcher.fuzzy(term, term.words, row, &self.lowered);
            }
        }
        let mut edits = matcher.edits;
        edits.sort_by_key(|edit| edit.words.start);
        edits
    }
}

impl Term {
    fn new(value: &str) -> Self {
        let words: Vec<&str> = value.split_whitespace().collect();
        let target = lowercased(&words.join(" "));
        let target_characters = cluster_count(&target);
        Self {
            value: value.to_owned(),
            characters: cluster_count(value),
            words: words.len(),
            target: Window::new(target),
            target_characters,
            threshold: match target_characters {
                0..FUZZY_MIN_CHARACTERS => 0,
                4..=5 => 1,
                6..=9 => 2,
                _ => 3,
            },
        }
    }

    fn longest_window(&self) -> usize {
        if self.threshold == 0 {
            self.words
        } else {
            self.words + 1
        }
    }

    fn accepts(&self, candidate: &Window) -> bool {
        !candidate.stops_short_of(&self.target)
            && edit_distance_within(&candidate.collapsed, &self.target.collapsed, self.threshold)
    }
}

#[derive(Debug, Clone)]
struct Window {
    text: String,
    collapsed: Vec<String>,
}

impl Window {
    fn new(text: String) -> Self {
        let mut collapsed: Vec<String> = Vec::new();
        for cluster in clusters(&text) {
            if collapsed.last().is_none_or(|last| last != cluster) {
                collapsed.push(cluster.to_owned());
            }
        }
        Self { text, collapsed }
    }

    fn stops_short_of(&self, target: &Window) -> bool {
        self.collapsed.len() < target.collapsed.len()
            && target.collapsed.starts_with(&self.collapsed)
    }
}

struct Edit<'a> {
    words: Range<usize>,
    term: &'a str,
}

struct Scan<'a> {
    text: &'a str,
    words: Vec<Range<usize>>,
    isolated_after: Vec<bool>,
}

impl<'a> Scan<'a> {
    fn new(text: &'a str) -> Self {
        let mut words: Vec<Range<usize>> = Vec::new();
        let mut isolated_after: Vec<bool> = Vec::new();
        let mut at = 0;
        let mut inside_word = false;
        for cluster in clusters(text) {
            let end = at + cluster.len();
            if is_word_cluster(cluster) {
                if inside_word && let Some(word) = words.last_mut() {
                    word.end = end;
                } else {
                    words.push(at..end);
                    isolated_after.push(false);
                }
                inside_word = true;
            } else {
                if let Some(isolated) = isolated_after.last_mut()
                    && !cluster.chars().all(char::is_whitespace)
                {
                    *isolated = true;
                }
                inside_word = false;
            }
            at = end;
        }
        Self {
            text,
            words,
            isolated_after,
        }
    }

    fn source(&self, words: &Range<usize>) -> Range<usize> {
        self.words[words.start].start..self.words[words.end - 1].end
    }

    fn space_after(&self, word: usize) -> Option<usize> {
        let start = self.words[word].end;
        let end = self
            .words
            .get(word + 1)
            .map_or(self.text.len(), |next| next.start);
        let separator = &self.text[start..end];
        match separator.find(char::is_whitespace) {
            Some(offset) => Some(start + offset),
            None if end == self.text.len() => Some(end),
            None => None,
        }
    }

    fn is_inside_edit(&self, at: usize, edits: &[Edit<'_>]) -> bool {
        let next = edits.partition_point(|edit| self.source(&edit.words).end <= at);
        edits
            .get(next)
            .is_some_and(|edit| self.source(&edit.words).start < at)
    }

    fn rewritten(&self, range: Range<usize>, edits: &[Edit<'_>]) -> String {
        let mut out = String::with_capacity(range.len());
        let mut at = range.start;
        let first = edits.partition_point(|edit| self.source(&edit.words).start < range.start);
        for edit in &edits[first..] {
            let source = self.source(&edit.words);
            if source.end > range.end {
                break;
            }
            out.push_str(&self.text[at..source.start]);
            out.push_str(edit.term);
            at = source.end;
        }
        out.push_str(&self.text[at..range.end]);
        out
    }
}

type Row = Vec<Option<Window>>;

struct Matcher<'scan, 'text, 'term> {
    scan: &'scan Scan<'text>,
    consumed: Vec<bool>,
    edits: Vec<Edit<'term>>,
}

impl<'term> Matcher<'_, '_, 'term> {
    fn row<'rows>(&self, rows: &'rows mut BTreeMap<usize, Row>, size: usize) -> &'rows mut Row {
        rows.entry(size).or_insert_with(|| {
            let starts = (self.scan.words.len() + 1).saturating_sub(size);
            std::iter::repeat_with(|| None).take(starts).collect()
        })
    }

    fn recase(&mut self, term: &'term Term, row: &mut Row) {
        self.replace_matches(term, term.words, row, |matcher, start, candidate| {
            let words = start..start + term.words;
            candidate.text == term.target.text
                && matcher.scan.text[matcher.scan.source(&words)] != *term.value
        });
    }

    fn fuzzy(&mut self, term: &'term Term, size: usize, row: &mut Row, glossary: &HashSet<String>) {
        self.replace_matches(term, size, row, |_, _, candidate| {
            candidate.text != term.target.text
                && !glossary.contains(&candidate.text)
                && term.accepts(candidate)
        });
    }

    fn replace_matches(
        &mut self,
        term: &'term Term,
        size: usize,
        row: &mut Row,
        matches: impl Fn(&Self, usize, &Window) -> bool,
    ) {
        let mut start = 0;
        while start < row.len() {
            let words = start..start + size;
            if !self.is_open(&words) {
                start += 1;
                continue;
            }
            let candidate = &*row[start].get_or_insert_with(|| self.window(&words));
            if matches(&*self, start, candidate) {
                self.consumed[words.clone()].fill(true);
                self.edits.push(Edit {
                    words,
                    term: &term.value,
                });
                start += size;
            } else {
                start += 1;
            }
        }
    }

    fn is_open(&self, words: &Range<usize>) -> bool {
        !self.consumed[words.clone()].contains(&true)
            && !self.scan.isolated_after[words.start..words.end - 1].contains(&true)
    }

    fn window(&self, words: &Range<usize>) -> Window {
        let text = self.scan.words[words.clone()]
            .iter()
            .map(|word| lowercased(&self.scan.text[word.clone()]))
            .collect::<Vec<_>>()
            .join(" ");
        Window::new(text)
    }
}

fn edit_distance_within(left: &[String], right: &[String], limit: usize) -> bool {
    if left.len().abs_diff(right.len()) > limit {
        return false;
    }
    let mut previous: Vec<usize> = (0..=right.len()).collect();
    for (row, left_character) in left.iter().enumerate() {
        let mut current = Vec::with_capacity(right.len() + 1);
        current.push(row + 1);
        for (column, right_character) in right.iter().enumerate() {
            let substitution = previous[column] + usize::from(left_character != right_character);
            let insertion = current[column] + 1;
            let deletion = previous[column + 1] + 1;
            current.push(substitution.min(insertion).min(deletion));
        }
        previous = current;
    }
    previous[right.len()] <= limit
}
