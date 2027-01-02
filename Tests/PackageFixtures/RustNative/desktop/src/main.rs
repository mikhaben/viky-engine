use std::error::Error;
use std::num::NonZeroUsize;
use std::sync::mpsc::{Receiver, TryRecvError, sync_channel};
use std::thread;

use viky_audio::{AudioFailure, AudioSource, GraphEpoch, Packet, Read};
use viky_mic::{Microphone, Selection};
use viky_pcm::Mono16k;

const DEVICE: &str = "fixture:stereo-48k";

struct Recorded {
    callbacks: Option<Receiver<Vec<f32>>>,
    converter: Option<Mono16k>,
    audio: Vec<f32>,
    next_sample: i64,
}

impl Recorded {
    fn start(callbacks: Receiver<Vec<f32>>) -> Result<Self, Box<dyn Error>> {
        let stereo = NonZeroUsize::new(2).ok_or("two channels")?;
        Ok(Self {
            callbacks: Some(callbacks),
            converter: Some(Mono16k::new(48_000, stereo)?),
            audio: Vec::new(),
            next_sample: 0,
        })
    }
}

fn broken(error: viky_pcm::FormatError) -> AudioFailure {
    AudioFailure::UnsupportedFormat {
        detail: error.to_string(),
    }
}

impl AudioSource for Recorded {
    fn read(&mut self) -> Result<Read<'_>, AudioFailure> {
        self.audio.clear();
        let Some(converter) = &mut self.converter else {
            return Ok(Read::End);
        };
        match self.callbacks.as_ref().map(Receiver::try_recv) {
            Some(Ok(callback)) => converter.push(&callback, &mut self.audio).map_err(broken)?,
            Some(Err(TryRecvError::Empty)) => return Ok(Read::Pending),
            Some(Err(TryRecvError::Disconnected)) | None => {
                if let Some(converter) = self.converter.take() {
                    converter.finish(&mut self.audio).map_err(broken)?;
                }
            }
        }
        if self.audio.is_empty() {
            return Ok(Read::Pending);
        }
        let start_sample = self.next_sample;
        self.next_sample += self.audio.len() as i64;
        Ok(Read::Packet(Packet {
            device: DEVICE,
            epoch: GraphEpoch(1),
            start_sample,
            captured_at_ns: None,
            samples: &self.audio,
        }))
    }

    fn stop(&mut self) -> Result<(), AudioFailure> {
        Ok(())
    }

    fn cancel(&mut self) {
        self.callbacks = None;
        self.converter = None;
    }
}

fn record(source: &mut dyn AudioSource) -> Result<Vec<f32>, AudioFailure> {
    let mut take = Vec::new();
    loop {
        match source.read()? {
            Read::Packet(packet) => {
                assert_eq!(packet.start_sample, take.len() as i64);
                take.extend_from_slice(packet.samples);
            }
            Read::Pending => thread::yield_now(),
            Read::End => return Ok(take),
        }
    }
}

fn speak(frames: usize) -> Receiver<Vec<f32>> {
    let (callback, callbacks) = sync_channel(4);
    thread::spawn(move || {
        let mut sent = 0;
        while sent < frames {
            let count = 480.min(frames - sent);
            if callback.send(vec![0.25; count * 2]).is_err() {
                return;
            }
            sent += count;
        }
    });
    callbacks
}

fn main() -> Result<(), Box<dyn Error>> {
    let take = record(&mut Recorded::start(speak(48_001))?)?;
    assert_eq!(take.len(), 16_000);
    assert!(
        take[400..15_600]
            .iter()
            .all(|sample| (sample - 0.25).abs() < 0.001)
    );

    let mut cancelled = Recorded::start(speak(48_000))?;
    cancelled.cancel();
    assert_eq!(cancelled.read()?, Read::End);

    let open: fn(Selection, NonZeroUsize) -> Result<Microphone, AudioFailure> = Microphone::open;
    let list = viky_mic::inputs;
    std::hint::black_box((open, list));
    println!("desktop fixture: ok");
    Ok(())
}
