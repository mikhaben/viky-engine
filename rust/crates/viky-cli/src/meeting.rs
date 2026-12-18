use std::collections::{BTreeSet, VecDeque};

use viky_meeting::{
    Call, Completion, Effect, Event, Grid, Input, LabelledWindow, LaneConfig, LaneTimeline,
    MeetingConfig, MeetingResult, MeetingSession, MeetingState, ReplayRequest, Request,
    SAMPLE_RATE, Segment, Source, SpeakerId, TextState, Transcript, WindowIndex, code,
};

use Source::{Microphone, System};

const ORIGIN: f64 = 10.0;
const WINDOW_FRAMES: usize = 480_000;
const ID_SEED: [u8; 16] = [7; 16];
const LAYOUT: [(Source, f64, f64); 4] = [
    (Microphone, 0.0, 30.0),
    (System, 0.0, 30.0),
    (Microphone, 30.0, 30.5),
    (System, 30.0, 31.0),
];

pub(crate) fn run() -> crate::Outcome {
    let archives = fixture_archives()?;
    let complete = replay(&archives, false)?;
    let complete_segments = complete.merged_segments();
    check_replay(
        &complete,
        &complete_segments,
        &LAYOUT,
        MeetingState::Completed,
    )?;
    if !complete.source_failures.is_empty() || complete.duration_seconds != 31.0 {
        return Err("uninterrupted replay reported a failure or lost part of the timeline".into());
    }

    let partial = replay(&archives, true)?;
    let partial_segments = partial.merged_segments();
    check_replay(
        &partial,
        &partial_segments,
        &LAYOUT[..3],
        MeetingState::Partial,
    )?;
    if partial.source_failures.len() != 1
        || !partial
            .source_failures
            .get(&System)
            .is_some_and(|failure| failure.code == code::DEFERRED_SHORT_READ)
        || partial_segments.as_slice() != &complete_segments[..3]
    {
        return Err(
            "system archive loss changed the surviving segments or was not attributed".into(),
        );
    }

    let merged = check_grid_merge(complete, &complete_segments)?;
    let ids = |segments: &[Segment]| segments.iter().map(Segment::id).collect::<Vec<_>>();
    println!(
        "microphone_frames={} system_frames={} replay_ids={:?} partial_ids={:?} merged_ids={:?}",
        archives[slot(Microphone)].len(),
        archives[slot(System)].len(),
        ids(&complete_segments),
        ids(&partial_segments),
        ids(&merged),
    );
    println!(
        "complete_raw={} partial_raw={} merged={} partial_lanes={:?} system_read=truncated",
        complete_segments.len(),
        partial.raw_segments.len(),
        merged.len(),
        partial.lane_outcomes,
    );
    Ok(())
}

fn fixture_archives() -> Result<[Vec<f32>; 2], Box<dyn std::error::Error>> {
    let mut lanes = Source::ALL.map(|_| LaneTimeline::new(ORIGIN));
    let mut archives = Source::ALL.map(|_| Vec::new());
    let arrivals = [
        (System, 10.0, 16_000, 0.5, 0),
        (Microphone, 10.0, 8_000, 0.25, 0),
        (System, 11.0 - 1.0 / SAMPLE_RATE, 1, -0.5, 16_000),
        (System, 40.0, 16_000, 0.5, WINDOW_FRAMES),
        (Microphone, 40.0, 8_000, 0.25, WINDOW_FRAMES),
    ];
    for (source, start, count, value, expected_start) in arrivals {
        let lane = slot(source);
        let end = start + count as f64 / SAMPLE_RATE;
        let first = usize::try_from(lanes[lane].place(start, end, count)?)?;
        if first != expected_start {
            return Err(format!(
                "{source} packet at {start} s mapped to frame {first}, expected {expected_start}"
            )
            .into());
        }
        archives[lane].resize(first, 0.0);
        archives[lane].resize(first + count, value);
    }
    if archives[slot(Microphone)].len() != 488_000 || archives[slot(System)].len() != 496_000 {
        return Err("timestamped fixture did not preserve the independent archive extents".into());
    }
    Ok(archives)
}

fn slot(source: Source) -> usize {
    match source {
        Microphone => 0,
        System => 1,
    }
}

fn replay(
    archives: &[Vec<f32>; 2],
    truncate_system: bool,
) -> Result<MeetingResult, Box<dyn std::error::Error>> {
    let lane = LaneConfig {
        streaming: false,
        window_seconds: Grid::DELIVERY.seconds(),
    };
    let mut session = MeetingSession::new(MeetingConfig {
        system: lane,
        microphone: Some(lane),
        labels_speakers: false,
        finalization_deadline_seconds: None,
    })?;
    let mut pending = VecDeque::from(session.step(
        ORIGIN,
        Input::Replay(ReplayRequest {
            id_seed: ID_SEED,
            sources: BTreeSet::from(Source::ALL),
        }),
    )?);
    let mut decoded = BTreeSet::new();
    let mut prepared = BTreeSet::new();
    let mut inspected = BTreeSet::new();
    let mut read_until = [0; 2];
    let mut published = None;
    let mut settled = None;
    let mut read_was_short = false;
    while let Some(effect) = pending.pop_front() {
        let (epoch, request) = match effect {
            Effect::Request { epoch, request } => (epoch, request),
            Effect::Returned {
                call: Call::Replay,
                result,
            } => {
                result?;
                continue;
            }
            Effect::Emit(Event::Finished(result)) if published.is_none() => {
                published = Some(result);
                continue;
            }
            Effect::Settled(result) if settled.is_none() => {
                settled = Some(result);
                continue;
            }
            Effect::Emit(Event::Finished(_)) | Effect::Settled(_) => {
                return Err("replay produced duplicate terminal effects".into());
            }
            Effect::Emit(_) => continue,
            Effect::Returned { call, .. } => {
                return Err(format!("replay returned from an unexpected {call:?} call").into());
            }
        };
        let mut complete = |completion| -> crate::Outcome {
            pending.extend(session.step(ORIGIN, Input::Completion { epoch, completion })?);
            Ok(())
        };
        match request {
            Request::PrepareRecognizer { source } => {
                if !prepared.insert(source) {
                    return Err(format!("{source} recognizer prepared twice").into());
                }
                complete(Completion::RecognizerPrepared {
                    source,
                    result: Ok(()),
                })?;
            }
            Request::InspectArchive { source } => {
                if !inspected.insert(source) {
                    return Err(format!("{source} archive inspected twice").into());
                }
                complete(Completion::ArchiveInspected {
                    source,
                    result: Ok(archives[slot(source)].len() as u64),
                })?;
            }
            Request::ReadArchive {
                source,
                start_sample,
                sample_count,
            } => {
                let start = usize::try_from(start_sample)?;
                let count = usize::try_from(sample_count)?;
                let lane = slot(source);
                let archive = &archives[lane];
                if start != read_until[lane] || (source == System && read_was_short) {
                    return Err(format!(
                        "{source} archive requested frame {start} after reading to {}",
                        read_until[lane]
                    )
                    .into());
                }
                let Some(samples) = start
                    .checked_add(count)
                    .and_then(|end| archive.get(start..end))
                    .filter(|samples| !samples.is_empty())
                else {
                    return Err(format!(
                        "invalid {source} archive read at {start} for {count} frames"
                    )
                    .into());
                };
                let available = if truncate_system && source == System {
                    WINDOW_FRAMES.saturating_sub(start).min(samples.len())
                } else {
                    samples.len()
                };
                read_until[lane] = start + available;
                read_was_short |= available < samples.len();
                complete(Completion::ArchiveRead {
                    source,
                    start_sample,
                    result: Ok(samples[..available].into()),
                })?;
            }
            Request::DecodeWindow {
                source,
                window,
                samples,
            } => {
                let expected = match window {
                    WindowIndex(0) => &archives[slot(source)][..WINDOW_FRAMES],
                    WindowIndex(1) => &archives[slot(source)][WINDOW_FRAMES..],
                    _ => {
                        return Err(format!("unexpected {source} decode window {window:?}").into());
                    }
                };
                if samples.as_ref() != expected || !decoded.insert((source, window)) {
                    return Err(format!(
                        "wrong PCM or duplicate decode for {source} window {window:?}"
                    )
                    .into());
                }
                complete(Completion::Recognized {
                    source,
                    window,
                    text: fixture_text(source, window),
                    state: TextState::Final,
                })?;
                complete(Completion::RecognitionEnded {
                    source,
                    window,
                    failure: None,
                })?;
            }
            Request::StartTimer { .. }
            | Request::CancelTimer { .. }
            | Request::CancelRecognition { .. }
            | Request::CancelArchiveRead { .. }
            | Request::CancelTake => {}
            _ => {
                return Err("replay requested work outside the archive and decoder fixture".into());
            }
        }
    }
    let Some(result) = settled else {
        return Err("replay stopped requesting work before settling".into());
    };
    if session.is_active()
        || published.as_deref() != Some(result.as_ref())
        || read_was_short != truncate_system
        || decoded.len() != if truncate_system { 3 } else { 4 }
    {
        return Err("replay did not settle once after decoding the expected windows".into());
    }
    Ok(*result)
}

fn fixture_text(source: Source, window: WindowIndex) -> String {
    format!("{} fixture {}", source.name(), window.0)
}

fn check_replay(
    result: &MeetingResult,
    segments: &[Segment],
    expected: &[(Source, f64, f64)],
    state: MeetingState,
) -> crate::Outcome {
    let projection: Vec<_> = segments
        .iter()
        .map(|part| (part.source(), part.start_seconds(), part.end_seconds()))
        .collect();
    if result.state != state
        || result.raw_segments.len() != expected.len()
        || projection.as_slice() != expected
        || segments.iter().any(|part| {
            let window = WindowIndex(if part.start_seconds() == 0.0 { 0 } else { 1 });
            part.text() != fixture_text(part.source(), window)
        })
        || segments
            .iter()
            .map(Segment::id)
            .collect::<BTreeSet<_>>()
            .len()
            != expected.len()
    {
        return Err(format!(
            "expected {state:?} and projection {expected:?}, got {:?} and {projection:?}",
            result.state,
        )
        .into());
    }
    Ok(())
}

fn check_grid_merge(
    mut saved: MeetingResult,
    segments: &[Segment],
) -> Result<Vec<Segment>, Box<dyn std::error::Error>> {
    let mut projection = Transcript::new(Grid::DELIVERY);
    for part in &saved.raw_segments {
        projection.add_raw(part.clone());
    }
    let speaker = SpeakerId::lane_owner();
    let raw_microphone = &segments[2];
    let labelled_microphone = Segment::new(
        raw_microphone.id(),
        Microphone,
        30.0,
        30.5,
        raw_microphone.text(),
        Some(speaker),
    )
    .ok_or("could not construct the labelled microphone fixture")?;
    let windows = [
        LabelledWindow {
            source: System,
            index: WindowIndex(0),
            start_seconds: 0.0,
            end_seconds: 30.0,
            segments: Vec::new(),
        },
        LabelledWindow {
            source: Microphone,
            index: WindowIndex(1),
            start_seconds: 30.0,
            end_seconds: 30.5,
            segments: vec![labelled_microphone.clone()],
        },
    ];
    for window in &windows {
        projection.add_window(window.clone());
    }
    saved.labelled_windows.extend(windows);
    let merged = projection.merged();
    if merged
        != [
            segments[0].clone(),
            labelled_microphone,
            segments[3].clone(),
        ]
        || saved.merged_segments() != merged
        || projection.raw() != saved.raw_segments.as_slice()
        || raw_microphone.speaker().is_some()
    {
        return Err("grid merge changed raw data, crossed lanes, or changed segment IDs".into());
    }
    Ok(merged)
}
