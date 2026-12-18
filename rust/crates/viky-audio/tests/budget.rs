use std::num::NonZeroUsize;

use viky_audio::{AudioQueue, Clip, Next, Overflow, PushFailure, SampleBudget, Segment};

#[expect(
    clippy::unwrap_used,
    reason = "frozen when this crate joined the workspace lints"
)]
fn limit(samples: usize) -> NonZeroUsize {
    NonZeroUsize::new(samples).unwrap()
}

fn segment(start_sample: i64, count: usize) -> Segment {
    Segment {
        start_sample,
        captured_at_ns: None,
        range: 0..count,
        gap: None,
    }
}

fn clip(start_sample: i64, count: usize) -> Clip {
    Clip {
        start_sample,
        samples: vec![0.5; count],
        gap: None,
    }
}

#[test]
fn a_stalled_consumer_gets_the_accepted_audio_and_then_the_terminal() {
    let budget = SampleBudget::new(limit(200));
    let mut queue = AudioQueue::new(budget.clone());
    let samples = [0.5; 100];
    queue.push(&segment(0, 100), &samples).unwrap();
    queue.push(&segment(100, 100), &samples).unwrap();
    let overflow = Overflow {
        limit: 200,
        used: 200,
        requested: 100,
    };
    assert_eq!(
        queue.push(&segment(200, 100), &samples),
        Err(PushFailure::Overflow(overflow))
    );

    queue.close("overflow");
    queue.close("stopped");
    assert_eq!(
        queue.push(&segment(200, 100), &samples),
        Err(PushFailure::Closed)
    );
    assert_eq!(queue.pop(), Next::Audio(clip(0, 100)));
    assert_eq!(queue.pop(), Next::Audio(clip(100, 100)));
    assert_eq!(queue.pop(), Next::Ended("overflow"));
    assert_eq!(budget.used(), 0);
}

#[test]
fn queues_sharing_a_process_budget_cannot_exceed_it_together() {
    let process = SampleBudget::new(limit(250));
    let first = process.within(limit(200));
    let second = process.within(limit(200));
    let held = first.reserve(150).unwrap();

    assert_eq!(
        second.reserve(150).unwrap_err(),
        Overflow {
            limit: 250,
            used: 150,
            requested: 150,
        }
    );
    assert_eq!(second.used(), 0);
    assert_eq!(
        first.reserve(60).unwrap_err(),
        Overflow {
            limit: 200,
            used: 150,
            requested: 60,
        }
    );
    assert_eq!(process.used(), 150);

    drop(held);
    assert_eq!(second.reserve(200).unwrap().samples(), 200);
}

#[test]
fn discarding_a_take_returns_its_audio_to_the_budget() {
    let budget = SampleBudget::new(limit(100));
    let mut queue = AudioQueue::<()>::new(budget.clone());
    queue.push(&segment(0, 100), &[0.5; 100]).unwrap();
    queue.discard();
    assert_eq!(budget.used(), 0);
    assert_eq!(queue.pop(), Next::Empty);
}
