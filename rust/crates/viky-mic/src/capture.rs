use std::num::NonZeroUsize;
use std::sync::{Arc, OnceLock};

use rtrb::{Consumer, Producer, RingBuffer};
use viky_audio::{AudioFailure, DeviceId, GraphEpoch, Overflow, Packet, Read};
use viky_pcm::{FormatError, Mono16k};

pub(crate) type Fault = Arc<OnceLock<AudioFailure>>;

pub(crate) struct Feed {
    ring: Producer<f32>,
    fault: Fault,
    channels: NonZeroUsize,
}

pub(crate) struct Capture {
    device: DeviceId,
    epoch: GraphEpoch,
    ring: Consumer<f32>,
    fault: Fault,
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
    let capacity = capacity_frames
        .get()
        .checked_mul(channels.get())
        .ok_or_else(|| AudioFailure::UnsupportedFormat {
            detail: format!(
                "capacity_frames={capacity_frames} with channels={channels} is too large"
            ),
        })?;
    let (producer, consumer) = RingBuffer::new(capacity);
    let fault = Fault::default();
    let feed = Feed {
        ring: producer,
        fault: Arc::clone(&fault),
        channels,
    };
    let capture = Capture {
        device,
        epoch,
        ring: consumer,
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
    pub(crate) fn fault(&self) -> Fault {
        Arc::clone(&self.fault)
    }

    pub(crate) fn admit<T: Copy>(&mut self, interleaved: &[T], sample: impl Fn(T) -> f32) {
        if self.fault.get().is_some() {
            return;
        }
        match self.ring.write_chunk_uninit(interleaved.len()) {
            Ok(chunk) => {
                chunk.fill_from_iter(interleaved.iter().map(|value| sample(*value)));
            }
            Err(_) => {
                let limit = self.ring.buffer().capacity();
                let _ = self.fault.set(AudioFailure::Overflow(Overflow {
                    limit: limit / self.channels,
                    used: (limit - self.ring.slots()) / self.channels,
                    requested: interleaved.len() / self.channels,
                }));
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
        self.fault = Fault::default();
    }

    pub(crate) fn read(&mut self) -> Result<Read<'_>, AudioFailure> {
        self.converted.clear();
        let fault = self.fault.get().cloned();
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
