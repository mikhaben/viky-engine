use std::num::NonZeroUsize;
use std::sync::atomic::{AtomicU64, Ordering};

use cpal::traits::{DeviceTrait, StreamTrait};
use cpal::{FromSample, InputCallbackInfo, Sample, SampleFormat, SizedSample};
use viky_audio::{AudioFailure, AudioSource, DeviceId, GraphEpoch, Read};

use crate::capture::{Capture, Feed, capture};
use crate::device::{Selection, find, opening, recording_format};

static NEXT_EPOCH: AtomicU64 = AtomicU64::new(1);

pub struct Microphone {
    capture: Capture,
    stream: Option<cpal::Stream>,
}

impl Microphone {
    pub fn open(selection: Selection, capacity_frames: NonZeroUsize) -> Result<Self, AudioFailure> {
        let (device, id) = find(&selection)?;
        let format = recording_format(&device, &id)?;
        let channels = NonZeroUsize::new(usize::from(format.channels())).ok_or_else(|| {
            AudioFailure::UnsupportedFormat {
                detail: format!("{id} has no channels"),
            }
        })?;
        let epoch = GraphEpoch(NEXT_EPOCH.fetch_add(1, Ordering::Relaxed));
        let (feed, capture) = capture(
            id.clone(),
            epoch,
            format.sample_rate(),
            channels,
            capacity_frames,
        )?;
        let config = format.config();
        let stream = match format.sample_format() {
            SampleFormat::F32 => start::<f32>(&device, &id, config, feed),
            SampleFormat::I16 => start::<i16>(&device, &id, config, feed),
            SampleFormat::U16 => start::<u16>(&device, &id, config, feed),
            SampleFormat::I32 => start::<i32>(&device, &id, config, feed),
            other => Err(AudioFailure::UnsupportedFormat {
                detail: other.to_string(),
            }),
        }?;
        Ok(Self {
            capture,
            stream: Some(stream),
        })
    }
}

fn start<T>(
    device: &cpal::Device,
    id: &DeviceId,
    config: cpal::StreamConfig,
    feed: Feed,
) -> Result<cpal::Stream, AudioFailure>
where
    T: SizedSample,
    f32: FromSample<T>,
{
    let (heard, failed) = callbacks::<T>(feed);
    let stream = device
        .build_input_stream(config, heard, failed, None)
        .map_err(|error| opening(&error, Some(id)))?;
    stream.play().map_err(|error| opening(&error, Some(id)))?;
    Ok(stream)
}

fn callbacks<T>(
    mut feed: Feed,
) -> (
    impl FnMut(&[T], &InputCallbackInfo) + Send + 'static,
    impl FnMut(cpal::Error) + Send + 'static,
)
where
    T: SizedSample,
    f32: FromSample<T>,
{
    let fault = feed.fault();
    (
        move |samples: &[T], _: &InputCallbackInfo| feed.admit(samples, f32::from_sample),
        move |error: cpal::Error| fault.report(error.kind()),
    )
}

impl AudioSource for Microphone {
    fn read(&mut self) -> Result<Read<'_>, AudioFailure> {
        self.capture.read()
    }

    fn stop(&mut self) -> Result<(), AudioFailure> {
        self.capture.stopped();
        self.stream = None;
        Ok(())
    }

    fn cancel(&mut self) {
        self.stream = None;
        self.capture.discard();
    }
}

#[cfg(test)]
mod tests;
