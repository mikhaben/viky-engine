use crate::failure::{Failure, code};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DetectorId(pub String);

#[derive(Debug, Clone, PartialEq)]
pub enum SpeechEvidence {
    Unavailable,
    LoudnessOnly { peak: f32 },
    NoSpeech { detector: DetectorId },
    Speech { detector: DetectorId },
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum BlankRecovery {
    #[default]
    Unpromoted,
    Qualified {
        detector: DetectorId,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BlankVerdict {
    HasText,
    AcceptedBlank,
    Suspicious,
}

pub fn classify_blank(
    raw_text: &str,
    evidence: &SpeechEvidence,
    recovery: &BlankRecovery,
) -> BlankVerdict {
    if !raw_text.trim().is_empty() {
        return BlankVerdict::HasText;
    }
    match (evidence, recovery) {
        (
            SpeechEvidence::Speech { detector },
            BlankRecovery::Qualified {
                detector: qualified,
            },
        ) if detector == qualified => BlankVerdict::Suspicious,
        _ => BlankVerdict::AcceptedBlank,
    }
}

pub(crate) fn suspicious_blank() -> Failure {
    Failure::new(
        code::SUSPICIOUS_BLANK,
        "recognition returned no text although speech was detected",
    )
}
