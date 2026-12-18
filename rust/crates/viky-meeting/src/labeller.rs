use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::Arc;

use crate::failure::{Failure, FailureModule, code, lane_failure};
use crate::segment::{
    IdSource, LabelledWindow, Segment, Source, SpeakerId, SpeakerProfile, WindowIndex,
};
use crate::speakers::{Activity, ActivityTracker, best_match, normalized};
use crate::timeline::{Grid, SAMPLE_RATE, seconds_at};
use crate::turns::{MERGE_GAP_SECONDS, MINIMUM_TURN_SECONDS, SlotSpan, speaker_turns};

pub type Audio = Arc<[f32]>;

pub const LABELLER_FEED_CAPACITY_SAMPLES: usize = 480_000;
pub const MAXIMUM_PENDING_WINDOWS: usize = 2;
pub const EMBEDDING_SAMPLES: usize = 160_000;
pub const MINIMUM_EMBEDDING_SAMPLES: usize = 48_000;
const MINIMUM_DECODE_SAMPLES: usize = 4_800;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct OperationId(pub u64);

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum LabelMode {
    Live(Grid),
    Offline { max_turn_seconds: f64 },
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DiarizerShape {
    pub slot_count: usize,
    pub frame_seconds: f64,
    pub embeds_voices: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum LabelRequest {
    Diarize {
        operation: OperationId,
        samples: Audio,
    },
    FinishDiarizer {
        operation: OperationId,
    },
    Embed {
        operation: OperationId,
        samples: Audio,
    },
    DecodeTurn {
        operation: OperationId,
        samples: Audio,
    },
}

impl LabelRequest {
    pub(crate) fn operation(&self) -> OperationId {
        match self {
            LabelRequest::Diarize { operation, .. }
            | LabelRequest::FinishDiarizer { operation }
            | LabelRequest::Embed { operation, .. }
            | LabelRequest::DecodeTurn { operation, .. } => *operation,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum LabelResult {
    Probabilities(Vec<f32>),
    Embedding(Vec<f32>),
    Text(String),
}

#[derive(Clone, Debug, PartialEq)]
pub enum LabelOutput {
    Request(LabelRequest),
    Window(LabelledWindow),
    Segments(Vec<Segment>),
    Remap {
        from: SpeakerId,
        to: SpeakerId,
        name: Option<String>,
    },
    Finished {
        end_seconds: f64,
    },
    Failed(Failure),
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Analysis {
    Opening,
    Idle,
    Diarizing(OperationId),
    Flushing(OperationId),
    Embedding { operation: OperationId, slot: usize },
    Complete,
    Failed,
}

#[derive(Debug)]
enum Queued {
    Audio(Audio),
    Silence(u64),
}

#[derive(Clone, Copy, Debug)]
struct WindowBounds {
    index: WindowIndex,
    start_seconds: f64,
    end_seconds: f64,
}

#[derive(Debug)]
struct Job {
    window: Option<WindowBounds>,
    turns: Vec<SlotSpan>,
    texts: Vec<String>,
}

impl Job {
    fn start_seconds(&self) -> f64 {
        match self.window {
            Some(window) => window.start_seconds,
            None => self.turns.first().map_or(0.0, |turn| turn.start_seconds),
        }
    }
}

#[derive(Debug)]
pub struct LaneLabeller {
    source: Source,
    mode: LabelMode,
    known_speakers: Vec<SpeakerProfile>,
    ids: IdSource,
    analysis: Analysis,
    next_operation: u64,
    outputs: Vec<LabelOutput>,

    queue: VecDeque<Queued>,
    queued_samples: usize,
    input_cursor: u64,
    input_ended: bool,
    flushed: bool,

    tracker: Option<ActivityTracker>,
    retained: Vec<f32>,
    retained_start: u64,
    total_samples: u64,
    closed_runs: Vec<SlotSpan>,
    uncut_output: bool,
    next_window: WindowIndex,
    emitted_through: f64,

    jobs: VecDeque<Job>,
    decoding: Option<OperationId>,
    reported_finish: bool,

    slot_speakers: BTreeMap<usize, SpeakerId>,
    matches_voices: bool,
    solo: BTreeMap<usize, Vec<f32>>,
    embedding_queue: VecDeque<usize>,
    embedded: BTreeSet<usize>,
    claimed: BTreeSet<SpeakerId>,
    profiles: BTreeMap<usize, SpeakerProfile>,
}

impl LaneLabeller {
    pub fn new(
        source: Source,
        mode: LabelMode,
        known_speakers: Vec<SpeakerProfile>,
        id_seed: [u8; 16],
    ) -> Self {
        Self::with_ids(source, mode, known_speakers, IdSource::new(id_seed))
    }

    pub(crate) fn with_ids(
        source: Source,
        mode: LabelMode,
        known_speakers: Vec<SpeakerProfile>,
        ids: IdSource,
    ) -> Self {
        Self {
            source,
            mode,
            known_speakers,
            ids,
            analysis: Analysis::Opening,
            next_operation: 0,
            outputs: Vec::new(),
            queue: VecDeque::new(),
            queued_samples: 0,
            input_cursor: 0,
            input_ended: false,
            flushed: false,
            tracker: None,
            retained: Vec::new(),
            retained_start: 0,
            total_samples: 0,
            closed_runs: Vec::new(),
            uncut_output: false,
            next_window: WindowIndex(0),
            emitted_through: 0.0,
            jobs: VecDeque::new(),
            decoding: None,
            reported_finish: false,
            slot_speakers: BTreeMap::new(),
            matches_voices: false,
            solo: BTreeMap::new(),
            embedding_queue: VecDeque::new(),
            embedded: BTreeSet::new(),
            claimed: BTreeSet::new(),
            profiles: BTreeMap::new(),
        }
    }

    pub fn opened(&mut self, shape: DiarizerShape) -> Vec<LabelOutput> {
        if self.analysis != Analysis::Opening {
            return Vec::new();
        }
        self.tracker = ActivityTracker::new(shape.slot_count, shape.frame_seconds);
        if self.tracker.is_none() {
            return self.fail(self.invalid_output(format!(
                "slot_count={}, frame_seconds={}",
                shape.slot_count, shape.frame_seconds
            )));
        }
        self.matches_voices = shape.embeds_voices && self.source == Source::System;
        self.analysis = Analysis::Idle;
        self.progress()
    }

    pub fn append(&mut self, start_sample: u64, samples: Audio) -> Vec<LabelOutput> {
        if self.input_ended || self.analysis == Analysis::Failed {
            return Vec::new();
        }
        let asked = samples.len();
        if matches!(self.mode, LabelMode::Live(_))
            && self.queued_samples + asked > LABELLER_FEED_CAPACITY_SAMPLES
        {
            return self.fail(Failure::audio_overflow(
                FailureModule::AudioInput,
                LABELLER_FEED_CAPACITY_SAMPLES,
                self.queued_samples,
                asked,
            ));
        }
        if start_sample > self.input_cursor {
            self.queue
                .push_back(Queued::Silence(start_sample - self.input_cursor));
        }
        self.input_cursor = start_sample + asked as u64;
        self.queued_samples += asked;
        self.queue.push_back(Queued::Audio(samples));
        self.progress()
    }

    pub fn end_input(&mut self) -> Vec<LabelOutput> {
        self.input_ended = true;
        self.progress()
    }

    pub fn complete(
        &mut self,
        operation: OperationId,
        result: Result<LabelResult, Failure>,
    ) -> Vec<LabelOutput> {
        if self.decoding == Some(operation) {
            self.decoding = None;
            return match result {
                Ok(LabelResult::Text(text)) => {
                    if let Some(job) = self.jobs.front_mut() {
                        job.texts.push(text);
                    }
                    self.progress()
                }
                Ok(_) => self.fail(self.mismatched_result("a turn decode")),
                Err(failure) => self.fail(failure),
            };
        }
        match self.analysis {
            Analysis::Diarizing(expected) | Analysis::Flushing(expected)
                if expected == operation =>
            {
                let flushing = matches!(self.analysis, Analysis::Flushing(_));
                match result {
                    Ok(LabelResult::Probabilities(values)) => self.diarized(&values, flushing),
                    Ok(_) => self.fail(self.mismatched_result("diarization")),
                    Err(failure) => self.fail(failure),
                }
            }
            Analysis::Embedding {
                operation: expected,
                slot,
            } if expected == operation => {
                self.analysis = Analysis::Idle;
                match result {
                    Ok(LabelResult::Embedding(vector)) => self.identify(slot, normalized(vector)),
                    Ok(_) | Err(_) => self.stop_matching_voices(),
                }
                self.progress()
            }
            _ => Vec::new(),
        }
    }

    pub fn speakers(&self) -> Vec<SpeakerProfile> {
        self.profiles.values().cloned().collect()
    }

    pub fn retained_samples(&self) -> usize {
        self.retained.len()
    }

    fn progress(&mut self) -> Vec<LabelOutput> {
        if let Err(failure) = self.advance() {
            return self.fail(failure);
        }
        std::mem::take(&mut self.outputs)
    }

    fn advance(&mut self) -> Result<(), Failure> {
        if self.analysis == Analysis::Idle && !self.request_next_embedding() {
            if std::mem::take(&mut self.uncut_output) {
                self.cut_turns()?;
                self.release_audio();
            }
            if self.flushed {
                self.analysis = Analysis::Complete;
            } else {
                self.request_next_diarization();
            }
        }
        self.advance_decoding();
        if self.analysis == Analysis::Complete && self.jobs.is_empty() && !self.reported_finish {
            self.reported_finish = true;
            self.outputs.push(LabelOutput::Finished {
                end_seconds: seconds_at(self.total_samples),
            });
        }
        Ok(())
    }

    fn request_next_diarization(&mut self) {
        let Some(samples) = self.next_queued_audio() else {
            if self.input_ended {
                let operation = self.allocate_operation();
                self.analysis = Analysis::Flushing(operation);
                self.request(LabelRequest::FinishDiarizer { operation });
            }
            return;
        };
        self.retained.extend_from_slice(&samples);
        self.total_samples += samples.len() as u64;
        let operation = self.allocate_operation();
        self.analysis = Analysis::Diarizing(operation);
        self.request(LabelRequest::Diarize { operation, samples });
    }

    fn next_queued_audio(&mut self) -> Option<Audio> {
        match self.queue.pop_front()? {
            Queued::Audio(samples) => {
                self.queued_samples -= samples.len();
                Some(samples)
            }
            Queued::Silence(remaining) => {
                let count = remaining.min(LABELLER_FEED_CAPACITY_SAMPLES as u64);
                if remaining > count {
                    self.queue.push_front(Queued::Silence(remaining - count));
                }
                Some(vec![0.0; count as usize].into())
            }
        }
    }

    fn diarized(&mut self, probabilities: &[f32], flushing: bool) -> Vec<LabelOutput> {
        let Some(tracker) = &mut self.tracker else {
            return Vec::new();
        };
        let Some(activity) = tracker.consume(probabilities) else {
            return self.fail(self.invalid_output(format!(
                "probability_count={} is not a whole number of frames",
                probabilities.len()
            )));
        };
        let open = tracker.open_run();
        let last = if flushing { tracker.finish() } else { None };
        let Activity { closed, solo } = activity;
        self.closed_runs.extend(closed);
        let voiced: Vec<usize> = self
            .closed_runs
            .iter()
            .chain(&open)
            .map(|run| run.slot)
            .collect();
        for slot in voiced {
            self.speaker_for(slot);
        }
        self.closed_runs.extend(last);
        self.collect_solo_speech(&solo);
        self.queue_embeddings(EMBEDDING_SAMPLES);
        if flushing {
            self.queue_embeddings(MINIMUM_EMBEDDING_SAMPLES);
            self.flushed = true;
        }
        self.uncut_output = true;
        self.analysis = Analysis::Idle;
        self.progress()
    }

    fn speaker_for(&mut self, slot: usize) -> SpeakerId {
        if self.source == Source::Microphone {
            return SpeakerId::lane_owner();
        }
        let ids = &mut self.ids;
        self.slot_speakers
            .entry(slot)
            .or_insert_with(|| SpeakerId::new(ids.next_id().to_string()))
            .clone()
    }

    fn collect_solo_speech(&mut self, ranges: &[SlotSpan]) {
        if !self.matches_voices {
            return;
        }
        for range in ranges {
            if self.embedded.contains(&range.slot) {
                continue;
            }
            let held = self.solo.entry(range.slot).or_default();
            let needed = EMBEDDING_SAMPLES.saturating_sub(held.len());
            let lower = retained_offset(range.start_seconds, self.retained_start);
            let upper = retained_offset(range.end_seconds, self.retained_start)
                .min(self.retained.len())
                .min(lower + needed);
            if upper > lower {
                held.extend_from_slice(&self.retained[lower..upper]);
            }
        }
    }

    fn queue_embeddings(&mut self, minimum_samples: usize) {
        for (&slot, samples) in &self.solo {
            if samples.len() >= minimum_samples && !self.embedding_queue.contains(&slot) {
                self.embedding_queue.push_back(slot);
            }
        }
    }

    fn request_next_embedding(&mut self) -> bool {
        let Some(slot) = self.embedding_queue.pop_front() else {
            return false;
        };
        let samples = self.solo.remove(&slot).unwrap_or_default();
        self.embedded.insert(slot);
        let operation = self.allocate_operation();
        self.analysis = Analysis::Embedding { operation, slot };
        self.request(LabelRequest::Embed {
            operation,
            samples: samples.into(),
        });
        true
    }

    fn identify(&mut self, slot: usize, embedding: Vec<f32>) {
        let current = self.speaker_for(slot);
        let known = best_match(&embedding, &self.known_speakers, &self.claimed)
            .map(|profile| (profile.id.clone(), profile.name.clone()));
        let (id, name) = match known {
            Some((id, name)) => {
                self.claimed.insert(id.clone());
                self.slot_speakers.insert(slot, id.clone());
                self.outputs.push(LabelOutput::Remap {
                    from: current,
                    to: id.clone(),
                    name: name.clone(),
                });
                (id, name)
            }
            None => (current, None),
        };
        self.profiles.insert(
            slot,
            SpeakerProfile {
                id,
                name,
                embedding,
            },
        );
    }

    fn stop_matching_voices(&mut self) {
        self.matches_voices = false;
        self.solo.clear();
        self.embedding_queue.clear();
    }

    fn cut_turns(&mut self) -> Result<(), Failure> {
        let Some((finalized_seconds, open)) = self
            .tracker
            .as_ref()
            .map(|tracker| (tracker.finalized_seconds(), tracker.open_run()))
        else {
            return Ok(());
        };
        match self.mode {
            LabelMode::Live(grid) => self.cut_windows(grid, finalized_seconds, open),
            LabelMode::Offline { max_turn_seconds } => {
                self.cut_settled_turns(max_turn_seconds, finalized_seconds, open);
                Ok(())
            }
        }
    }

    fn cut_windows(
        &mut self,
        grid: Grid,
        finalized_seconds: f64,
        open: Option<SlotSpan>,
    ) -> Result<(), Failure> {
        let audio_end = seconds_at(self.total_samples);
        loop {
            let start = grid.edge(self.next_window);
            let edge = grid.edge(self.next_window.next());
            let end = if self.flushed {
                if start >= audio_end {
                    return Ok(());
                }
                edge.min(audio_end)
            } else {
                if edge > finalized_seconds {
                    return Ok(());
                }
                edge
            };
            let runs: Vec<SlotSpan> = self.closed_runs.iter().copied().chain(open).collect();
            let seams: Vec<f64> = [start, edge]
                .into_iter()
                .filter(|&cut| cut <= end)
                .filter(|&cut| {
                    runs.iter().any(|run| {
                        let reaches =
                            run.end_seconds > cut || (Some(*run) == open && run.end_seconds >= cut);
                        run.start_seconds < cut && reaches
                    })
                })
                .collect();
            let clipped: Vec<SlotSpan> = runs
                .iter()
                .filter_map(|run| run.clipped(start, end))
                .collect();
            let turns = speaker_turns(&clipped, None, &seams);
            let decoding = self.jobs.iter().filter(|job| !job.turns.is_empty()).count();
            if !self.flushed && !turns.is_empty() && decoding >= MAXIMUM_PENDING_WINDOWS {
                return Err(Failure::new(
                    FailureModule::Stt,
                    code::LABELLER_BACKLOG,
                    format!(
                        "labeller backlog cap={MAXIMUM_PENDING_WINDOWS} windows, pending={}",
                        decoding + 1
                    ),
                ));
            }
            self.jobs.push_back(Job {
                window: Some(WindowBounds {
                    index: self.next_window,
                    start_seconds: start,
                    end_seconds: end,
                }),
                turns,
                texts: Vec::new(),
            });
            self.closed_runs.retain(|run| run.end_seconds > end);
            self.next_window = self.next_window.next();
        }
    }

    fn cut_settled_turns(
        &mut self,
        max_turn_seconds: f64,
        finalized_seconds: f64,
        open: Option<SlotSpan>,
    ) {
        let audio_end = seconds_at(self.total_samples);
        let runs: Vec<SlotSpan> = self
            .closed_runs
            .iter()
            .copied()
            .chain(open)
            .filter_map(|run| run.clipped(self.emitted_through, audio_end))
            .collect();
        let mut turns = speaker_turns(&runs, None, &[]);
        let settled_edge = finalized_seconds - MERGE_GAP_SECONDS;
        let silence_settled_every_turn =
            open.is_none() && turns.iter().all(|turn| turn.end_seconds < settled_edge);

        if self.flushed || silence_settled_every_turn {
            if let Some(last) = turns.last() {
                self.emitted_through = last.end_seconds;
            }
            if !self.flushed {
                self.closed_runs
                    .retain(|run| run.end_seconds >= settled_edge);
            }
        } else {
            let Some(mut held) = turns.pop() else {
                return;
            };
            while held.seconds() > max_turn_seconds + MINIMUM_TURN_SECONDS {
                let piece_end = held.start_seconds + max_turn_seconds;
                turns.push(SlotSpan {
                    end_seconds: piece_end,
                    ..held
                });
                held.start_seconds = piece_end;
            }
            self.emitted_through = held.start_seconds;
        }

        let emitted_through = self.emitted_through;
        self.closed_runs
            .retain(|run| run.end_seconds > emitted_through);
        let pieces: Vec<SlotSpan> = turns
            .into_iter()
            .flat_map(|turn| speaker_turns(&[turn], Some(max_turn_seconds), &[]))
            .collect();
        if !pieces.is_empty() {
            self.jobs.push_back(Job {
                window: None,
                turns: pieces,
                texts: Vec::new(),
            });
        }
    }

    fn advance_decoding(&mut self) {
        while self.decoding.is_none() {
            let Some(job) = self.jobs.front() else {
                return;
            };
            if let Some(&turn) = job.turns.get(job.texts.len()) {
                let samples = self.turn_audio(turn);
                let operation = self.allocate_operation();
                self.decoding = Some(operation);
                self.request(LabelRequest::DecodeTurn { operation, samples });
                return;
            }
            if let Some(job) = self.jobs.pop_front() {
                self.emit_job(job);
                self.release_audio();
            }
        }
    }

    fn emit_job(&mut self, job: Job) {
        let mut segments = Vec::with_capacity(job.turns.len());
        for (turn, text) in job.turns.iter().zip(&job.texts) {
            let speaker = self.speaker_for(turn.slot);
            segments.extend(Segment::new(
                self.ids.next_id(),
                self.source,
                turn.start_seconds,
                turn.end_seconds,
                text,
                Some(speaker),
            ));
        }
        self.outputs.push(match job.window {
            Some(window) => LabelOutput::Window(LabelledWindow {
                source: self.source,
                index: window.index,
                start_seconds: window.start_seconds,
                end_seconds: window.end_seconds,
                segments,
            }),
            None => LabelOutput::Segments(segments),
        });
    }

    fn turn_audio(&self, turn: SlotSpan) -> Audio {
        let length = self.retained.len();
        let lower = retained_offset(turn.start_seconds, self.retained_start).min(length);
        let upper = retained_offset(turn.end_seconds, self.retained_start).clamp(lower, length);
        let mut samples = self.retained[lower..upper].to_vec();
        if samples.len() < MINIMUM_DECODE_SAMPLES {
            samples.resize(MINIMUM_DECODE_SAMPLES, 0.0);
        }
        samples.into()
    }

    fn release_audio(&mut self) {
        let unread = match self.mode {
            LabelMode::Live(grid) => grid.edge(self.next_window),
            LabelMode::Offline { .. } => {
                let Some(tracker) = &self.tracker else {
                    return;
                };
                self.closed_runs
                    .first()
                    .copied()
                    .into_iter()
                    .chain(tracker.open_run())
                    .map(|run| run.start_seconds.max(self.emitted_through))
                    .fold(tracker.finalized_seconds(), f64::min)
            }
        };
        let keep_from = self
            .jobs
            .front()
            .map_or(unread, |job| unread.min(job.start_seconds()));
        let released = retained_offset(keep_from, self.retained_start).min(self.retained.len());
        if released > 0 {
            self.retained.drain(..released);
            self.retained_start += released as u64;
        }
    }

    fn fail(&mut self, failure: Failure) -> Vec<LabelOutput> {
        self.analysis = Analysis::Failed;
        self.decoding = None;
        self.queue.clear();
        self.queued_samples = 0;
        self.jobs.clear();
        self.retained = Vec::new();
        self.stop_matching_voices();
        let mut outputs = std::mem::take(&mut self.outputs);
        outputs.push(LabelOutput::Failed(failure));
        outputs
    }

    fn invalid_output(&self, detail: String) -> Failure {
        lane_failure(
            FailureModule::Stt,
            code::DIARIZER_INVALID_OUTPUT,
            self.source,
            format!("the diarizer returned an unusable shape: {detail}"),
        )
    }

    fn mismatched_result(&self, expected: &str) -> Failure {
        lane_failure(
            FailureModule::Stt,
            code::DIARIZER_INVALID_OUTPUT,
            self.source,
            format!("{expected} was answered with another operation's result"),
        )
    }

    fn request(&mut self, request: LabelRequest) {
        self.outputs.push(LabelOutput::Request(request));
    }

    fn allocate_operation(&mut self) -> OperationId {
        let operation = OperationId(self.next_operation);
        self.next_operation += 1;
        operation
    }
}

fn retained_offset(seconds: f64, retained_start: u64) -> usize {
    let sample = (seconds * SAMPLE_RATE).round() as u64;
    sample.saturating_sub(retained_start) as usize
}
