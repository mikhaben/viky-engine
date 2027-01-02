#![forbid(unsafe_code)]

use std::num::NonZeroUsize;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};

use viky_stt::{
    Failure, Hints, HintsSnapshot, LiveSttEngine, LiveTake, LiveWorker, PushRefusal, Transcript,
    TranscriptState, code,
};

struct Scripted<Run>(Run);

impl<Run> LiveSttEngine for Scripted<Run>
where
    Run: Fn(&mut dyn LiveTake, &dyn Fn() -> bool) -> Result<Transcript, Failure>,
{
    fn live(
        &self,
        take: &mut dyn LiveTake,
        _hints: HintsSnapshot,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Transcript, Failure> {
        (self.0)(take, cancelled)
    }
}

fn worker<Run>(max_samples: usize, run: Run) -> LiveWorker
where
    Run: Fn(&mut dyn LiveTake, &dyn Fn() -> bool) -> Result<Transcript, Failure>
        + Send
        + Sync
        + 'static,
{
    LiveWorker::spawn(
        Arc::new(Scripted(run)),
        HintsSnapshot::freeze(&Hints::default()),
        NonZeroUsize::new(max_samples).expect("a test limit is positive"),
    )
    .expect("the worker starts")
}

fn heard(text: &str, state: TranscriptState) -> Transcript {
    Transcript {
        text: text.to_owned(),
        state,
        language: None,
        confidence: None,
        words: None,
        segments: None,
    }
}

fn gate() -> (Sender<()>, Mutex<Receiver<()>>) {
    let (open, wait) = channel();
    (open, Mutex::new(wait))
}

fn pass(gate: &Mutex<Receiver<()>>) {
    gate.lock()
        .expect("one test thread waits")
        .recv()
        .expect("the test opens the gate");
}

#[test]
fn stop_drains_every_admitted_sample_in_order() {
    let worker = worker(64, |take, _| {
        let mut text = String::new();
        while let Some(pcm) = take.next()? {
            assert_eq!(pcm.rate_hz, 16_000);
            text.push_str(&format!("{:?}", pcm.mono));
        }
        Ok(heard(&text, TranscriptState::Final))
    });
    worker.try_push(vec![1.0, 2.0]).unwrap();
    worker.try_push(vec![3.0]).unwrap();
    assert_eq!(worker.finish().unwrap().text, "[1.0, 2.0][3.0]");
}

#[test]
fn queued_and_in_flight_samples_share_one_limit() {
    let (taken, has_taken) = channel();
    let (release, released) = gate();
    let worker = worker(10, move |take, _| {
        assert_eq!(take.next()?.unwrap().mono.len(), 6);
        taken.send(()).unwrap();
        pass(&released);
        while take.next()?.is_some() {
            taken.send(()).unwrap();
        }
        Ok(heard("", TranscriptState::Final))
    });
    worker.try_push(vec![0.5; 6]).unwrap();
    has_taken.recv().unwrap();

    let rejected = worker.try_push(vec![0.25; 5]).unwrap_err();
    assert_eq!(rejected.samples, vec![0.25; 5]);
    assert_eq!(
        rejected.refusal,
        PushRefusal::Full {
            limit: 10,
            used: 6,
            requested: 5
        }
    );
    assert_eq!(
        rejected.to_string(),
        "max_samples=10, used_samples=6, requested_samples=5"
    );

    worker.try_push(vec![0.25; 4]).unwrap();
    release.send(()).unwrap();
    has_taken.recv().unwrap();
    worker.try_push(rejected.samples).unwrap();
    worker.finish().unwrap();
}

#[test]
fn a_buffer_that_can_never_fit_is_not_reported_as_back_pressure() {
    let worker = worker(4, |take, _| {
        while take.next()?.is_some() {}
        Ok(heard("", TranscriptState::Final))
    });
    let rejected = worker.try_push(vec![0.0; 5]).unwrap_err();
    assert_eq!(
        rejected.refusal,
        PushRefusal::TooLarge {
            limit: 4,
            requested: 5
        }
    );
    worker.finish().unwrap();
}

#[test]
fn only_the_latest_preview_waits_for_the_host() {
    let (updated, has_updated) = channel();
    let worker = worker(8, move |take, _| {
        take.update(heard("one", TranscriptState::Preview))?;
        take.update(heard("one two", TranscriptState::Preview))?;
        updated.send(()).unwrap();
        while take.next()?.is_some() {}
        Ok(heard("One two.", TranscriptState::Final))
    });
    has_updated.recv().unwrap();
    assert_eq!(worker.take_preview().unwrap().text, "one two");
    assert_eq!(worker.take_preview(), None);
    assert_eq!(worker.finish().unwrap().text, "One two.");
}

#[test]
fn cancel_wakes_a_blocked_reader_and_discards_queued_audio() {
    let (taken, has_taken) = channel();
    let (ended, has_ended) = channel();
    let worker = worker(8, move |take, _| {
        taken.send(()).unwrap();
        let outcome = loop {
            match take.next() {
                Ok(Some(_)) => {}
                Ok(None) => break Ok(heard("late", TranscriptState::Final)),
                Err(failure) => break Err(failure),
            }
        };
        ended.send(outcome.clone()).unwrap();
        outcome
    });
    has_taken.recv().unwrap();
    worker.cancel_token().cancel();
    assert_eq!(has_ended.recv().unwrap().unwrap_err().code, code::CANCELLED);
    assert_eq!(
        worker.try_push(vec![0.0]).unwrap_err().refusal,
        PushRefusal::Closed
    );
    assert_eq!(worker.finish().unwrap_err().code, code::CANCELLED);
}

#[test]
fn cancel_during_the_final_decode_drops_the_late_result() {
    let (decoding, is_decoding) = channel();
    let (release, released) = gate();
    let worker = worker(8, move |take, cancelled| {
        while take.next()?.is_some() {}
        decoding.send(()).unwrap();
        pass(&released);
        assert!(cancelled());
        assert_eq!(
            take.update(heard("late", TranscriptState::Preview))
                .unwrap_err()
                .code,
            code::CANCELLED
        );
        Ok(heard("late", TranscriptState::Final))
    });
    let token = worker.cancel_token();
    let finished = std::thread::spawn(move || worker.finish());
    is_decoding.recv().unwrap();
    token.cancel();
    release.send(()).unwrap();
    assert_eq!(finished.join().unwrap().unwrap_err().code, code::CANCELLED);
}

#[test]
fn dropping_the_handle_cancels_and_joins() {
    let engine_alive = Arc::new(());
    let held = Arc::clone(&engine_alive);
    let worker = worker(8, move |take, _| {
        let _held = &held;
        while take.next()?.is_some() {}
        Ok(heard("", TranscriptState::Final))
    });
    drop(worker);
    assert_eq!(Arc::strong_count(&engine_alive), 1);
}

#[test]
fn a_failed_engine_closes_admission_and_keeps_its_own_error() {
    let worker = worker(8, |take, _| {
        take.next()?;
        Err(Failure::new("stt-model-missing", "no pack"))
    });
    worker.try_push(vec![0.0]).unwrap();
    loop {
        match worker.try_push(vec![0.0]) {
            Ok(()) => std::thread::yield_now(),
            Err(rejected) if rejected.refusal == PushRefusal::Closed => break,
            Err(_) => std::thread::yield_now(),
        }
    }
    assert_eq!(worker.finish().unwrap_err().code, "stt-model-missing");
}

#[test]
fn a_panicking_engine_settles_as_a_named_failure() {
    let worker = worker(8, |_, _| panic!("scripted engine panic"));
    assert_eq!(worker.finish().unwrap_err().code, code::LIVE_WORKER_FAILED);
}
