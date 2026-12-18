use std::cmp::Ordering;
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Source {
    Microphone,
    System,
}

impl Source {
    pub const ALL: [Source; 2] = [Source::Microphone, Source::System];

    pub fn name(self) -> &'static str {
        match self {
            Source::Microphone => "microphone",
            Source::System => "system",
        }
    }
}

impl fmt::Display for Source {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct WindowIndex(pub u64);

impl WindowIndex {
    pub(crate) fn next(self) -> Self {
        Self(self.0 + 1)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SegmentId(u128);

impl SegmentId {
    pub fn from_bytes(bytes: [u8; 16]) -> Self {
        Self(u128::from_be_bytes(bytes))
    }

    pub fn to_bytes(self) -> [u8; 16] {
        self.0.to_be_bytes()
    }
}

impl fmt::Display for SegmentId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let hex = format!("{:032X}", self.0);
        write!(
            formatter,
            "{}-{}-{}-{}-{}",
            &hex[..8],
            &hex[8..12],
            &hex[12..16],
            &hex[16..20],
            &hex[20..]
        )
    }
}

impl fmt::Debug for SegmentId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, formatter)
    }
}

#[derive(Clone, Debug)]
pub(crate) struct IdSource {
    high: u64,
    low: u64,
}

impl IdSource {
    pub(crate) fn new(seed: [u8; 16]) -> Self {
        let seed = u128::from_be_bytes(seed);
        Self {
            high: (seed >> 64) as u64,
            low: seed as u64,
        }
    }

    pub(crate) fn fork(&mut self) -> Self {
        Self::new(self.next_id().to_bytes())
    }

    pub(crate) fn next_id(&mut self) -> SegmentId {
        const UUID_VERSION_8: u64 = 0x8000;
        const UUID_VARIANT_10: u64 = 0x8000_0000_0000_0000;
        let high = (split_mix(&mut self.high) & !0xF000) | UUID_VERSION_8;
        let low = (split_mix(&mut self.low) & (u64::MAX >> 2)) | UUID_VARIANT_10;
        SegmentId((u128::from(high) << 64) | u128::from(low))
    }
}

fn split_mix(state: &mut u64) -> u64 {
    *state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
    let mut value = *state;
    value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    value = (value ^ (value >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    value ^ (value >> 31)
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SpeakerId(String);

impl SpeakerId {
    pub const LANE_OWNER: &'static str = "self";

    pub fn new(id: impl Into<String>) -> Self {
        Self(id.into())
    }

    pub fn lane_owner() -> Self {
        Self::new(Self::LANE_OWNER)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct SpeakerProfile {
    pub id: SpeakerId,
    pub name: Option<String>,
    pub embedding: Vec<f32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Segment {
    id: SegmentId,
    source: Source,
    start_seconds: f64,
    end_seconds: f64,
    text: String,
    speaker: Option<SpeakerId>,
}

impl Segment {
    pub fn new(
        id: SegmentId,
        source: Source,
        start_seconds: f64,
        end_seconds: f64,
        text: &str,
        speaker: Option<SpeakerId>,
    ) -> Option<Self> {
        let text = text.trim();
        let valid = start_seconds.is_finite()
            && end_seconds.is_finite()
            && start_seconds >= 0.0
            && end_seconds >= start_seconds
            && !text.is_empty();
        valid.then(|| Self {
            id,
            source,
            start_seconds: start_seconds + 0.0,
            end_seconds: end_seconds + 0.0,
            text: text.to_owned(),
            speaker,
        })
    }

    pub fn id(&self) -> SegmentId {
        self.id
    }

    pub fn source(&self) -> Source {
        self.source
    }

    pub fn start_seconds(&self) -> f64 {
        self.start_seconds
    }

    pub fn end_seconds(&self) -> f64 {
        self.end_seconds
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn speaker(&self) -> Option<&SpeakerId> {
        self.speaker.as_ref()
    }

    pub fn rename_speaker(&mut self, from: &SpeakerId, to: &SpeakerId) {
        if self.speaker.as_ref() == Some(from) {
            self.set_speaker(to.clone());
        }
    }

    pub(crate) fn set_speaker(&mut self, speaker: SpeakerId) {
        self.speaker = Some(speaker);
    }

    pub fn transcript_order(&self, other: &Self) -> Ordering {
        self.start_seconds
            .total_cmp(&other.start_seconds)
            .then_with(|| self.end_seconds.total_cmp(&other.end_seconds))
            .then_with(|| self.source.cmp(&other.source))
            .then_with(|| self.id.cmp(&other.id))
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct LabelledWindow {
    pub source: Source,
    pub index: WindowIndex,
    pub start_seconds: f64,
    pub end_seconds: f64,
    pub segments: Vec<Segment>,
}

impl LabelledWindow {
    pub fn rename_speaker(&mut self, from: &SpeakerId, to: &SpeakerId) {
        for segment in &mut self.segments {
            segment.rename_speaker(from, to);
        }
    }
}
