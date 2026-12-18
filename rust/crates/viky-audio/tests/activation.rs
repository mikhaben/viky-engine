use std::num::{NonZeroU32, NonZeroUsize};

use viky_audio::{
    ActivationEvent, ActivationPhase, ActivationPolicy, Activator, Arbiter, AudioFailure, Clip,
    DeviceId, EndCause, GraphEpoch, Lease, NANOS_PER_SAMPLE, OwnerId, Packet, SampleBudget,
};

const WINDOW: usize = 800;
const ATTACK: i64 = 3_200;
const HANGOVER: i64 = 24_000;
const LOUD: f32 = 0.1;
const QUIET: f32 = 0.001;
const CLOCK_ORIGIN: u64 = 5_000_000_000;

const VOICE_POLICY: ActivationPolicy = ActivationPolicy {
    speech_threshold_dbfs: -40.0,
    window_samples: NonZeroU32::new(WINDOW as u32).unwrap(),
    attack_samples: ATTACK as u64,
    hangover_samples: HANGOVER as u64,
};

struct Microphone {
    arbiter: Arbiter,
    lease: Lease,
    epoch: GraphEpoch,
    next_sample: i64,
}

impl Microphone {
    #[expect(
        clippy::unwrap_used,
        reason = "frozen when this crate joined the workspace lints"
    )]
    fn new() -> Self {
        let mut arbiter = Arbiter::new();
        let lease = arbiter.acquire(DeviceId::new("mic"), OwnerId(1)).unwrap();
        Self {
            arbiter,
            lease,
            epoch: GraphEpoch(1),
            next_sample: 0,
        }
    }

    fn now(&self) -> u64 {
        CLOCK_ORIGIN + self.next_sample as u64 * NANOS_PER_SAMPLE
    }

    #[expect(
        clippy::unwrap_used,
        reason = "frozen when this crate joined the workspace lints"
    )]
    fn pause(&mut self, paused: bool) {
        self.arbiter.pause(self.lease, self.now(), paused).unwrap();
    }

    #[expect(
        clippy::unwrap_used,
        reason = "frozen when this crate joined the workspace lints"
    )]
    fn hear(
        &mut self,
        activator: &mut Activator,
        amplitude: f32,
        samples: i64,
        packet_samples: usize,
    ) -> Vec<ActivationEvent> {
        let mut events = Vec::new();
        let mut remaining = samples as usize;
        while remaining > 0 {
            let count = remaining.min(packet_samples);
            let audio = vec![amplitude; count];
            let packet = Packet {
                device: "mic",
                epoch: self.epoch,
                start_sample: self.next_sample,
                captured_at_ns: Some(self.now()),
                samples: &audio,
            };
            let admitted = self.arbiter.admit(self.lease, &packet).unwrap();
            events.extend(activator.feed(&admitted).unwrap());
            self.next_sample += count as i64;
            remaining -= count;
        }
        events
    }
}

#[derive(Debug, Default, PartialEq)]
struct Heard {
    edges: Vec<(i64, Option<EndCause>)>,
    audio: Vec<(i64, i64)>,
}

fn summarize(events: &[ActivationEvent]) -> Heard {
    let mut heard = Heard::default();
    for event in events {
        match event {
            ActivationEvent::Level { .. } => {}
            ActivationEvent::Started {
                at_sample,
                pre_roll,
            } => {
                heard.edges.push((*at_sample, None));
                if let Some(clip) = pre_roll {
                    extend(&mut heard.audio, clip);
                }
            }
            ActivationEvent::Audio(clip) => extend(&mut heard.audio, clip),
            ActivationEvent::Ended { at_sample, cause } => {
                heard.edges.push((*at_sample, Some(*cause)));
            }
        }
    }
    heard
}

fn extend(audio: &mut Vec<(i64, i64)>, clip: &Clip) {
    let end = clip.start_sample + clip.samples.len() as i64;
    match audio.last_mut() {
        Some(last) if last.1 == clip.start_sample => last.1 = end,
        _ => audio.push((clip.start_sample, end)),
    }
}

#[expect(
    clippy::unwrap_used,
    reason = "frozen when this crate joined the workspace lints"
)]
fn armed(microphone: &Microphone) -> Activator {
    let mut activator = Activator::new(VOICE_POLICY).unwrap();
    activator.arm(microphone.lease, microphone.now()).unwrap();
    activator
}

#[expect(
    clippy::unwrap_used,
    reason = "frozen when this crate joined the workspace lints"
)]
fn armed_with_pre_roll(microphone: &Microphone, samples: usize) -> Activator {
    let samples = NonZeroUsize::new(samples).unwrap();
    let budget = SampleBudget::new(samples);
    let mut activator = Activator::with_pre_roll(VOICE_POLICY, samples, &budget).unwrap();
    activator.arm(microphone.lease, microphone.now()).unwrap();
    activator
}

#[test]
fn speech_edges_land_on_the_same_samples_for_every_packet_size() {
    for packet_samples in [480, 800, 1_365, 4_096, 40_000] {
        let mut microphone = Microphone::new();
        let mut activator = armed(&microphone);
        let mut events = microphone.hear(&mut activator, QUIET, 8_000, packet_samples);
        events.extend(microphone.hear(&mut activator, LOUD, 16_000, packet_samples));
        events.extend(microphone.hear(&mut activator, QUIET, 32_000, packet_samples));

        let started = 8_000 + ATTACK;
        let ended = 24_000 + HANGOVER;
        assert_eq!(
            summarize(&events),
            Heard {
                edges: vec![(started, None), (ended, Some(EndCause::Silence))],
                audio: vec![(started, ended)],
            },
            "packet_samples={packet_samples}"
        );
        assert_eq!(activator.phase(), ActivationPhase::Draining);
    }
}

#[test]
fn a_click_shorter_than_the_attack_never_starts_a_take() {
    let mut microphone = Microphone::new();
    let mut activator = armed(&microphone);
    let mut events = Vec::new();
    for amplitude in [LOUD, QUIET, LOUD, QUIET] {
        events.extend(microphone.hear(&mut activator, amplitude, ATTACK - WINDOW as i64, 1_365));
    }
    assert_eq!(summarize(&events), Heard::default());
    assert_eq!(activator.phase(), ActivationPhase::Armed);
}

#[test]
fn pre_roll_covers_the_onset_without_repeating_a_sample() {
    let mut microphone = Microphone::new();
    let mut activator = armed_with_pre_roll(&microphone, 4_000);
    let mut events = microphone.hear(&mut activator, QUIET, 8_000, 1_365);
    events.extend(microphone.hear(&mut activator, LOUD, 8_000, 1_365));
    let started = 8_000 + ATTACK;
    assert_eq!(
        summarize(&events),
        Heard {
            edges: vec![(started, None)],
            audio: vec![(started - 4_000, 16_000)],
        }
    );
}

#[test]
fn pre_roll_after_a_take_never_reaches_back_into_it() {
    let mut microphone = Microphone::new();
    let mut activator = armed_with_pre_roll(&microphone, 16_000);
    microphone.hear(&mut activator, LOUD, 8_000, 800);
    assert_eq!(
        activator.stop(),
        Some(ActivationEvent::Ended {
            at_sample: 8_000,
            cause: EndCause::Stopped,
        })
    );
    let while_draining = microphone.hear(&mut activator, LOUD, 8_000, 800);
    assert_eq!(summarize(&while_draining), Heard::default());

    assert_eq!(activator.drained(), ActivationPhase::Armed);
    let next = microphone.hear(&mut activator, LOUD, 800, 800);
    assert_eq!(
        summarize(&next),
        Heard {
            edges: vec![(16_800, None)],
            audio: vec![(8_000, 16_800)],
        }
    );
}

#[test]
fn audio_captured_before_arming_is_never_used_even_if_it_arrives_later() {
    let mut microphone = Microphone::new();
    let armed_at = microphone.now() + 8_000 * NANOS_PER_SAMPLE;
    let samples = NonZeroUsize::new(16_000).unwrap();
    let budget = SampleBudget::new(samples);
    let mut activator = Activator::with_pre_roll(VOICE_POLICY, samples, &budget).unwrap();
    activator.arm(microphone.lease, armed_at).unwrap();

    let events = microphone.hear(&mut activator, LOUD, 12_000, 1_365);
    let heard = summarize(&events);
    assert_eq!(heard.edges, [(8_000 + ATTACK, None)]);
    assert_eq!(heard.audio, [(8_000, 12_000)]);
}

#[test]
fn a_pause_clears_the_pre_roll_and_restarts_the_attack() {
    let mut microphone = Microphone::new();
    let mut activator = armed_with_pre_roll(&microphone, 16_000);
    microphone.hear(&mut activator, LOUD, 2_400, 800);
    microphone.pause(true);
    microphone.hear(&mut activator, LOUD, 8_000, 800);
    microphone.pause(false);
    let resumed_at = microphone.next_sample;
    let events = microphone.hear(&mut activator, LOUD, 4_000, 800);
    let heard = summarize(&events);
    assert_eq!(heard.edges, [(resumed_at + ATTACK, None)]);
    assert_eq!(heard.audio, [(resumed_at, resumed_at + 4_000)]);
}

#[test]
fn a_graph_change_clears_the_pre_roll() {
    let mut microphone = Microphone::new();
    let mut activator = armed_with_pre_roll(&microphone, 16_000);
    microphone.hear(&mut activator, LOUD, 2_400, 800);
    microphone.epoch = GraphEpoch(2);
    let events = microphone.hear(&mut activator, LOUD, 4_000, 800);
    assert_eq!(summarize(&events).audio, [(2_400, 6_400)]);
}

#[test]
fn a_take_resumed_from_a_pause_waits_for_speech_before_silence_can_end_it() {
    let mut microphone = Microphone::new();
    let mut activator = armed(&microphone);
    microphone.hear(&mut activator, LOUD, 8_000, 800);
    microphone.pause(true);
    microphone.hear(&mut activator, LOUD, 8_000, 800);
    microphone.pause(false);

    let thinking = microphone.hear(&mut activator, QUIET, 3 * HANGOVER, 800);
    assert!(summarize(&thinking).edges.is_empty());
    microphone.hear(&mut activator, LOUD, 800, 800);
    let silent_from = microphone.next_sample;
    let finished = microphone.hear(&mut activator, QUIET, HANGOVER, 800);
    assert_eq!(
        summarize(&finished).edges,
        [(silent_from + HANGOVER, Some(EndCause::Silence))]
    );
}

#[test]
fn disarming_keeps_the_take_in_progress_and_stays_disarmed() {
    let mut microphone = Microphone::new();
    let mut activator = armed(&microphone);
    microphone.hear(&mut activator, LOUD, 8_000, 800);
    assert_eq!(
        activator.disarm(),
        Some(ActivationEvent::Ended {
            at_sample: 8_000,
            cause: EndCause::Disarmed,
        })
    );
    assert_eq!(activator.disarm(), None);
    assert_eq!(
        activator.arm(microphone.lease, microphone.now()),
        Err(AudioFailure::ActivationInUse {
            phase: ActivationPhase::Draining,
        })
    );
    assert_eq!(activator.drained(), ActivationPhase::Disarmed);
    let events = microphone.hear(&mut activator, LOUD, 8_000, 800);
    assert!(events.is_empty());
}

#[test]
fn a_device_change_needs_a_new_arm() {
    let mut microphone = Microphone::new();
    let mut activator = armed(&microphone);
    let previous = microphone.lease;
    microphone.lease = microphone
        .arbiter
        .rebind(previous, DeviceId::new("mic"))
        .unwrap();
    let audio = [LOUD; WINDOW];
    let packet = Packet {
        device: "mic",
        epoch: GraphEpoch(1),
        start_sample: 0,
        captured_at_ns: Some(CLOCK_ORIGIN),
        samples: &audio,
    };
    let admitted = microphone.arbiter.admit(microphone.lease, &packet).unwrap();
    assert_eq!(activator.feed(&admitted), Err(AudioFailure::StaleLease));
}

#[test]
fn a_capture_that_follows_its_device_keeps_running_without_the_old_pre_roll() {
    let mut microphone = Microphone::new();
    let mut activator = armed_with_pre_roll(&microphone, 16_000);
    let rebind = |microphone: &mut Microphone, activator: &mut Activator| {
        let previous = microphone.lease;
        microphone.lease = microphone
            .arbiter
            .rebind(previous, DeviceId::new("mic"))
            .unwrap();
        activator.follow(previous, microphone.lease).unwrap();
        assert_eq!(
            activator.follow(previous, microphone.lease),
            Err(AudioFailure::StaleLease)
        );
    };

    microphone.hear(&mut activator, LOUD, 2_400, 800);
    rebind(&mut microphone, &mut activator);
    let started = microphone.hear(&mut activator, LOUD, 4_000, 800);
    assert_eq!(
        summarize(&started),
        Heard {
            edges: vec![(2_400 + ATTACK, None)],
            audio: vec![(2_400, 6_400)],
        }
    );

    rebind(&mut microphone, &mut activator);
    let continued = microphone.hear(&mut activator, LOUD, 800, 800);
    assert_eq!(
        summarize(&continued),
        Heard {
            edges: Vec::new(),
            audio: vec![(6_400, 7_200)],
        }
    );
}

#[test]
fn a_pre_roll_larger_than_its_budget_is_refused() {
    let budget = SampleBudget::new(NonZeroUsize::new(1_000).unwrap());
    let refused =
        Activator::with_pre_roll(VOICE_POLICY, NonZeroUsize::new(1_001).unwrap(), &budget);
    assert!(matches!(refused, Err(AudioFailure::Overflow(_))));
    assert_eq!(budget.used(), 0);
}
