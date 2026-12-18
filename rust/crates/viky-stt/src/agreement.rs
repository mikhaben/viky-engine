use crate::transcript::NativeWord;

pub const LOW_CONFIDENCE_THRESHOLD: f32 = 0.15;
pub const MIN_AGREEMENT_WORDS: usize = 5;
pub const BOUNDARY_CONFIDENCE: f32 = 0.6;

const AGREEING_PASSES: usize = 3;
const BOUNDARY_WORDS: usize = 3;
const UNSTABLE_SENTENCE_ENDERS: usize = 3;
const SENTENCE_ENDERS: [char; 7] = ['.', '!', '?', '。', '！', '？', '…'];

#[derive(Debug, Clone, PartialEq)]
pub struct Commit {
    pub words: Vec<NativeWord>,
    pub through_seconds: f64,
}

#[derive(Debug, Clone, Default)]
pub struct WordAgreement {
    passes: Vec<Vec<NativeWord>>,
}

impl WordAgreement {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn fold(&mut self, pass: &[NativeWord]) -> Option<Commit> {
        if mean_confidence(pass)? < LOW_CONFIDENCE_THRESHOLD {
            return None;
        }
        if let Some(previous) = self.passes.last()
            && common_prefix(previous, pass) < MIN_AGREEMENT_WORDS
        {
            self.passes.clear();
        }
        self.passes.push(pass.to_vec());
        if self.passes.len() > AGREEING_PASSES {
            self.passes.remove(0);
        }
        let agreed = self.agreed_words()?;
        let enders: Vec<usize> = pass[..agreed]
            .iter()
            .enumerate()
            .filter(|(_, word)| ends_sentence(&word.text))
            .map(|(index, _)| index)
            .collect();
        let boundary = enders[enders.len().checked_sub(UNSTABLE_SENTENCE_ENDERS)?];
        self.commit(boundary + 1)
    }

    pub fn force_commit(&mut self) -> Option<Commit> {
        let cut = self.agreed_words()? - 1;
        if cut < MIN_AGREEMENT_WORDS {
            return None;
        }
        self.commit(cut)
    }

    fn agreed_words(&self) -> Option<usize> {
        if self.passes.len() < AGREEING_PASSES {
            return None;
        }
        let latest = self.passes.last()?;
        let agreed = self
            .passes
            .iter()
            .map(|pass| common_prefix(pass, latest))
            .min()?;
        (agreed >= MIN_AGREEMENT_WORDS).then_some(agreed)
    }

    fn commit(&mut self, cut: usize) -> Option<Commit> {
        let pass = self.passes.last()?;
        let through_seconds = pass.get(cut)?.start_seconds;
        let confident = pass[cut.saturating_sub(BOUNDARY_WORDS)..cut]
            .iter()
            .all(|word| {
                word.confidence
                    .is_some_and(|confidence| confidence >= BOUNDARY_CONFIDENCE)
            });
        if !confident || !through_seconds.is_finite() {
            return None;
        }
        let words = pass[..cut].to_vec();
        self.passes.clear();
        Some(Commit {
            words,
            through_seconds,
        })
    }
}

fn mean_confidence(pass: &[NativeWord]) -> Option<f32> {
    let scores: Vec<f32> = pass
        .iter()
        .filter_map(|word| word.confidence)
        .filter(|confidence| confidence.is_finite())
        .collect();
    (!scores.is_empty()).then(|| scores.iter().sum::<f32>() / scores.len() as f32)
}

fn common_prefix(left: &[NativeWord], right: &[NativeWord]) -> usize {
    left.iter()
        .zip(right)
        .take_while(|(left, right)| left.text == right.text)
        .count()
}

fn ends_sentence(word: &str) -> bool {
    word.trim().ends_with(SENTENCE_ENDERS)
}
