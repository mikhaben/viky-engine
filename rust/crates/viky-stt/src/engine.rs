use crate::failure::Failure;
use crate::hints::HintsSnapshot;
use crate::transcript::Transcript;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Pcm<'a> {
    pub mono: &'a [f32],
    pub rate_hz: u32,
}

pub trait SttEngine {
    fn transcribe(
        &self,
        audio: Pcm<'_>,
        hints: HintsSnapshot,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure>;
}

pub trait LiveSttEngine {
    fn live(
        &self,
        take: &mut dyn LiveTake,
        hints: HintsSnapshot,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure>;
}

pub trait LiveTake {
    fn next(&mut self) -> Result<Option<Pcm<'_>>, Failure>;
    fn update(&mut self, visible: Transcript) -> Result<(), Failure>;
}
