use crate::failure::AudioFailure;
use crate::intake::Packet;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Read<'a> {
    Packet(Packet<'a>),
    Pending,
    End,
}

pub trait AudioSource {
    fn read(&mut self) -> Result<Read<'_>, AudioFailure>;
    fn stop(&mut self) -> Result<(), AudioFailure>;
    fn cancel(&mut self);
}
