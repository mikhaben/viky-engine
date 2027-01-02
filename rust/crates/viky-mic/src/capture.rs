use std::num::NonZeroUsize;
use std::sync::Arc;

use rtrb::chunks::ChunkError;
use rtrb::{Consumer, Producer, RingBuffer};
use viky_audio::{AudioFailure, DeviceId, GraphEpoch, Packet, Read};
use viky_pcm::{FormatError, Mono16k};

use crate::fault::Fault;

const MOST_SAMPLES: usize = isize::MAX as usize / size_of::<f32>();

pub(crate) struct Feed {
    ring: Producer<f32>,
    fault: Arc<Fault>,
    channels: NonZeroUsize,
}

pub(crate) struct Capture {
    device: DeviceId,
    epoch: GraphEpoch,
    ring: Consumer<f32>,
    limit_frames: usize,
    fault: Arc<Fault>,
    converter: Option<Mono16k>,
    converted: Vec<f32>,
    next_sample: i64,
    stopped: bool,
}

pub(crate) fn capture(
    device: DeviceId,
    epoch: GraphEpoch,
    input_hz: u32,
    channels: NonZeroUsize,
    capacity_frames: NonZeroUsize,
) -> Result<(Feed, Capture), AudioFailure> {
    let converter = Mono16k::new(input_hz, channels).map_err(unsupported)?;
    let limit_frames = capacity_frames.get();
    let most_frames = MOST_SAMPLES / channels;
    if limit_frames > most_frames {
        return Err(AudioFailure::UnsupportedFormat {
            detail: format!(
                "capacity_frames={limit_frames} is over the limit of {most_frames} frames for channels={channels}; pass a smaller capacity"
            ),
        });
    }
    let (producer, consumer) = RingBuffer::new(limit_frames * channels.get());
    let fault = Arc::<Fault>::default();
    let feed = Feed {
        ring: producer,
        fault: Arc::clone(&fault),
        channels,
    };
    let capture = Capture {
        device,
        epoch,
        ring: consumer,
        limit_frames,
        fault,
        converter: Some(converter),
        converted: Vec::new(),
        next_sample: 0,
        stopped: false,
    };
    Ok((feed, capture))
}

fn unsupported(error: FormatError) -> AudioFailure {
    AudioFailure::UnsupportedFormat {
        detail: error.to_string(),
    }
}

impl Feed {
    pub(crate) fn fault(&self) -> Arc<Fault> {
        Arc::clone(&self.fault)
    }

    pub(crate) fn admit<T: Copy>(&mut self, interleaved: &[T], sample: impl Fn(T) -> f32) {
        if self.fault.is_raised() {
            return;
        }
        match self.ring.write_chunk_uninit(interleaved.len()) {
            Ok(chunk) => {
                chunk.fill_from_iter(interleaved.iter().map(|value| sample(*value)));
            }
            Err(ChunkError::TooFewSlots(free)) => {
                let used = self.ring.buffer().capacity() - free;
                self.fault
                    .overflow(used / self.channels, interleaved.len() / self.channels);
            }
        }
    }
}

impl Capture {
    pub(crate) fn stopped(&mut self) {
        self.stopped = true;
    }

    pub(crate) fn discard(&mut self) {
        self.stopped = true;
        self.converter = None;
        self.fault = Arc::default();
    }

    pub(crate) fn fault(&self) -> Option<AudioFailure> {
        self.fault.failure(&self.device, self.limit_frames)
    }

    pub(crate) fn read(&mut self) -> Result<Read<'_>, AudioFailure> {
        self.converted.clear();
        let fault = self.fault();
        let closed = self.ring.is_abandoned();
        if let Some(converter) = &mut self.converter
            && let Ok(chunk) = self.ring.read_chunk(self.ring.slots())
        {
            let (first, second) = chunk.as_slices();
            let heard: Vec<f32> = [first, second].concat();
            chunk.commit_all();
            converter
                .push(&heard, &mut self.converted)
                .map_err(unsupported)?;
        }
        let finished = fault.is_some() || closed;
        if finished
            && self.converted.is_empty()
            && let Some(converter) = self.converter.take()
        {
            converter.finish(&mut self.converted).map_err(unsupported)?;
        }
        if !self.converted.is_empty() {
            let start_sample = self.next_sample;
            self.next_sample += self.converted.len() as i64;
            return Ok(Read::Packet(Packet {
                device: self.device.as_str(),
                epoch: self.epoch,
                start_sample,
                captured_at_ns: None,
                samples: &self.converted,
            }));
        }
        match fault {
            Some(fault) => Err(fault),
            None if self.stopped && self.converter.is_none() => Ok(Read::End),
            None if closed => Err(AudioFailure::DeviceLost {
                device: self.device.clone(),
            }),
            None => Ok(Read::Pending),
        }
    }
}

#[cfg(test)]
mod tests;
