#![forbid(unsafe_code)]
#![cfg(any(target_os = "macos", target_os = "linux"))]

mod capture;
mod device;
mod fault;
mod microphone;

pub use device::{InputDevice, Selection, inputs};
pub use microphone::Microphone;
