use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::iter;

use viky_meeting::{
    Completion, DiarizerShape, Failure, Grid, LabelRequest, LabelResult, LabellingPlan,
    OfflineLabelling, Pass, PassEffect, RepairPlan, Request, SeamRepair, Segment, Source,
    SpeakerId, SpeakerProfile, code,
};

use crate::support::{Microphone, System, provider_failure, segment, summary};

const SECOND: u64 = 16_000;
const SHAPE: DiarizerShape = DiarizerShape {
    slot_count: 2,
    frame_seconds: 0.5,
    embeds_voices: true,
};

struct Host {
    archive_samples: BTreeMap<Source, u64>,
    longest_read: u64,
    probabilities: VecDeque<Vec<f32>>,
    embeddings: VecDeque<Vec<f32>>,
    decode: fn(usize) -> Result<String, Failure>,
    reads: Vec<(Source, u64, u64)>,
    decoded_samples: Vec<usize>,
    opened: Vec<Source>,
}

impl Host {
    fn new(archive_seconds: &[(Source, u64)]) -> Self {
        Self {
            archive_samples: archive_seconds
                .iter()
                .map(|&(source, seconds)| (source, seconds * SECOND))
                .collect(),
            longest_read: u64::MAX,
            probabilities: VecDeque::new(),
            embeddings: VecDeque::new(),
            decode: |turn| Ok(format!("turn-{turn}")),
            reads: Vec::new(),
            decoded_samples: Vec::new(),
            opened: Vec::new(),
        }
    }

    #[expect(
        clippy::unwrap_used,
        reason = "frozen when this crate joined the workspace lints"
    )]
    fn answer(&mut self, request: Request) -> Completion {
        match request {
            Request::OpenDiarizer { source } => {
                self.opened.push(source);
                Completion::DiarizerOpened {
                    source,
                    result: Ok(SHAPE),
                }
            }
            Request::ReadArchive {
                source,
                start_sample,
                sample_count,
            } => {
                self.reads.push((source, start_sample, sample_count));
                let available = self.archive_samples[&source].saturating_sub(start_sample);
                let read = sample_count.min(available).min(self.longest_read);
                Completion::ArchiveRead {
                    source,
                    start_sample,
                    result: Ok(vec![0.5; read as usize].into()),
                }
            }
            Request::Label { source, request } => {
                let (operation, result) = match request {
                    LabelRequest::Diarize { operation, .. } => {
                        let values = self.probabilities.pop_front().unwrap_or_default();
                        (operation, Ok(LabelResult::Probabilities(values)))
                    }
                    LabelRequest::FinishDiarizer { operation } => {
                        (operation, Ok(LabelResult::Probabilities(Vec::new())))
                    }
                    LabelRequest::Embed { operation, .. } => {
                        let embedding = self.embeddings.pop_front().unwrap();
                        (operation, Ok(LabelResult::Embedding(embedding)))
                    }
                    LabelRequest::DecodeTurn { operation, samples } => {
                        self.decoded_samples.push(samples.len());
                        let text = (self.decode)(self.decoded_samples.len());
                        (operation, text.map(LabelResult::Text))
                    }
                };
                Completion::Labelled {
                    source,
                    operation,
                    result,
                }
            }
            other => panic!("a pass never asks for {other:?}"),
        }
    }

    fn drive(&mut self, pass: &mut Pass) -> Vec<PassEffect> {
        let mut reported = Vec::new();
        let mut effects = pass.begin();
        loop {
            let mut next = None;
            for effect in effects {
                match effect {
                    PassEffect::Request(request) => {
                        assert_eq!(
                            next.replace(request),
                            None,
                            "a pass asks one thing at a time"
                        );
                    }
                    other => reported.push(other),
                }
            }
            let Some(request) = next else {
                return reported;
            };
            effects = pass.complete(self.answer(request));
        }
    }
}

fn voices(spans: &[(usize, usize)]) -> Vec<f32> {
    spans
        .iter()
        .flat_map(|&(slot, seconds)| {
            let mut frame = [0.1; 2];
            frame[slot] = 0.9;
            iter::repeat_n(frame, seconds * 2).flatten()
        })
        .collect()
}

fn labelling(host: &Host, known_speakers: Vec<SpeakerProfile>) -> Pass {
    Pass::Labelling(OfflineLabelling::new(LabellingPlan {
        id_seed: [7; 16],
        lane_samples: host.archive_samples.clone(),
        known_speakers,
        block_seconds: 30.0,
        max_turn_seconds: 60.0,
    }))
}

fn finished(reported: &[PassEffect]) -> (&[Segment], &[SpeakerProfile]) {
    match reported.last() {
        Some(PassEffect::Finished { segments, speakers }) => {
            (segments.as_slice(), speakers.as_slice())
        }
        other => panic!("the pass did not finish: {other:?}"),
    }
}

#[test]
fn offline_labels_join_blocks_and_rename_turns_a_later_block_identifies() {
    let mut host = Host::new(&[(System, 50), (Microphone, 10)]);
    host.probabilities = VecDeque::from([
        voices(&[(1, 6), (0, 24)]),
        voices(&[(1, 15), (0, 5)]),
        voices(&[(0, 10)]),
    ]);
    host.embeddings = VecDeque::from([vec![0.0, 3.0], vec![2.0, 0.0]]);
    let maria = SpeakerProfile {
        id: SpeakerId::new("maria"),
        name: Some("Maria".to_owned()),
        embedding: vec![1.0, 0.0],
    };
    let mut pass = labelling(&host, vec![maria.clone()]);
    let reported = host.drive(&mut pass);

    assert_eq!(host.opened, [System, Microphone]);
    assert_eq!(
        host.reads,
        [
            (System, 0, 480_000),
            (System, 480_000, 320_000),
            (Microphone, 0, 160_000),
        ]
    );
    assert_eq!(
        host.decoded_samples,
        [96_000, 384_000, 240_000, 80_000, 160_000]
    );
    let progress: Vec<(u64, u64)> = reported
        .iter()
        .filter_map(|effect| match effect {
            PassEffect::Progress {
                labelled_samples,
                total_samples,
            } => Some((*labelled_samples, *total_samples)),
            _ => None,
        })
        .collect();
    assert_eq!(
        progress,
        [(480_000, 960_000), (800_000, 960_000), (960_000, 960_000)]
    );

    let (segments, speakers) = finished(&reported);
    assert_eq!(
        segments.iter().map(summary).collect::<Vec<_>>(),
        [
            (System, 0.0, 6.0, "turn-1".to_owned()),
            (Microphone, 0.0, 10.0, "turn-5".to_owned()),
            (System, 6.0, 30.0, "turn-2".to_owned()),
            (System, 30.0, 45.0, "turn-3".to_owned()),
            (System, 45.0, 50.0, "turn-4".to_owned()),
        ]
    );
    assert_eq!(segments[0].speaker(), Some(&maria.id));
    assert_eq!(segments[1].speaker(), Some(&SpeakerId::lane_owner()));
    assert_eq!(segments[3].speaker(), Some(&maria.id));
    assert_eq!(segments[2].speaker(), segments[4].speaker());
    assert_ne!(segments[2].speaker(), Some(&maria.id));
    assert_eq!(speakers.len(), 2);
    assert_eq!(Some(&speakers[0].id), segments[2].speaker());
    assert_eq!(speakers[0].embedding, [0.0, 1.0]);
    assert_eq!(speakers[1], maria);
}

#[test]
fn a_partial_block_is_continued_from_where_the_archive_stopped() {
    let mut host = Host::new(&[(Microphone, 30)]);
    host.longest_read = 10 * SECOND;
    host.probabilities = iter::repeat_n(voices(&[(0, 10)]), 3).collect();
    let mut pass = labelling(&host, Vec::new());
    let reported = host.drive(&mut pass);
    assert_eq!(
        host.reads,
        [
            (Microphone, 0, 480_000),
            (Microphone, 160_000, 320_000),
            (Microphone, 320_000, 160_000),
        ]
    );
    assert_eq!(
        finished(&reported)
            .0
            .iter()
            .map(summary)
            .collect::<Vec<_>>(),
        [(Microphone, 0.0, 30.0, "turn-1".to_owned())]
    );
}

#[test]
fn lanes_without_audio_ask_for_nothing() {
    let mut host = Host::new(&[(System, 0)]);
    let mut pass = labelling(&host, Vec::new());
    let reported = host.drive(&mut pass);
    assert_eq!(reported.len(), 1);
    assert!(finished(&reported).0.is_empty());
    assert!(host.opened.is_empty());
}

#[test]
fn an_archive_that_stops_early_fails_its_lane_by_name() {
    let mut host = Host::new(&[(System, 60), (Microphone, 10)]);
    let mut pass = labelling(&host, Vec::new());
    host.archive_samples.insert(System, 480_000);
    let reported = host.drive(&mut pass);
    let Some(PassEffect::Failed { source, failure }) = reported.last() else {
        panic!("an unreadable range ends the pass, got {reported:?}");
    };
    assert_eq!(*source, System);
    assert_eq!(failure.code, code::ARCHIVE_EMPTY_BLOCK);
    assert_eq!(
        failure.message,
        "archive range was empty start_sample=480000, asked_samples=480000"
    );
    assert_eq!(host.opened, [System]);
}

#[test]
fn a_turn_that_cannot_be_decoded_ends_the_pass_with_its_own_failure() {
    let mut host = Host::new(&[(System, 30), (Microphone, 10)]);
    host.probabilities = VecDeque::from([voices(&[(0, 5), (1, 25)])]);
    host.embeddings = VecDeque::from([vec![1.0, 0.0]]);
    host.decode = |_| Err(provider_failure("decoder-failed"));
    let mut pass = labelling(&host, Vec::new());
    let reported = host.drive(&mut pass);
    assert_eq!(
        reported.last(),
        Some(&PassEffect::Failed {
            source: System,
            failure: provider_failure("decoder-failed"),
        })
    );
    let late = Completion::DiarizerOpened {
        source: Microphone,
        result: Ok(SHAPE),
    };
    assert!(pass.complete(late).is_empty());
}

#[test]
fn an_answer_the_pass_is_not_waiting_for_starts_no_second_read() {
    let host = Host::new(&[(System, 30)]);
    let mut pass = labelling(&host, Vec::new());
    pass.begin();
    let opened = Completion::DiarizerOpened {
        source: System,
        result: Ok(SHAPE),
    };
    assert_eq!(pass.complete(opened.clone()).len(), 1);
    assert!(pass.complete(opened).is_empty());
}

fn repair(host: &mut Host, segments: Vec<Segment>) -> Vec<Segment> {
    let mut pass = Pass::SeamRepair(SeamRepair::new(RepairPlan {
        segments,
        archived: host
            .archive_samples
            .keys()
            .copied()
            .collect::<BTreeSet<_>>(),
        grid: Grid::new(30.0),
        max_turn_seconds: 60.0,
    }));
    finished(&host.drive(&mut pass)).0.to_vec()
}

fn spoken(id: u8, start_seconds: f64, end_seconds: f64, speaker: &str) -> Segment {
    let text = format!("piece {id}");
    segment(id, System, start_seconds, end_seconds, &text, Some(speaker))
}

#[test]
fn pieces_across_grid_edges_become_one_turn_under_the_first_id() {
    let mut host = Host::new(&[(System, 90)]);
    let own_microphone = segment(9, Microphone, 24.0, 30.0, "mine", Some("self"));
    let repaired = repair(
        &mut host,
        vec![
            spoken(3, 60.0, 70.0, "x"),
            spoken(1, 25.0, 29.995, "x"),
            own_microphone.clone(),
            spoken(2, 30.0, 60.0, "x"),
        ],
    );
    assert_eq!(host.reads, [(System, 400_000, 720_000)]);
    assert_eq!(host.decoded_samples, [720_000]);
    assert_eq!(
        repaired,
        [
            own_microphone,
            segment(1, System, 25.0, 70.0, "turn-1", Some("x")),
        ]
    );
}

#[test]
fn only_one_speakers_touch_at_a_grid_edge_is_a_seam() {
    let input = vec![
        spoken(1, 20.0, 30.0, "x"),
        spoken(2, 30.0, 40.0, "y"),
        spoken(3, 40.0, 47.0, "y"),
        spoken(4, 47.0, 59.98, "y"),
        spoken(5, 60.0, 62.0, "y"),
        segment(6, System, 80.0, 90.0, "unlabelled", None),
        segment(7, System, 90.0, 95.0, "unlabelled", None),
    ];
    let mut host = Host::new(&[(System, 100)]);
    assert_eq!(repair(&mut host, input.clone()), input);
    assert!(host.reads.is_empty());
}

#[test]
fn a_long_chain_is_joined_in_spans_the_decoder_accepts() {
    let mut host = Host::new(&[(System, 120)]);
    let repaired = repair(
        &mut host,
        vec![
            spoken(1, 0.0, 30.0, "x"),
            spoken(2, 30.0, 60.0, "x"),
            spoken(3, 60.0, 90.0, "x"),
            spoken(4, 90.0, 120.0, "x"),
        ],
    );
    assert_eq!(
        host.reads,
        [(System, 0, 960_000), (System, 960_000, 960_000)]
    );
    assert_eq!(
        repaired,
        [
            segment(1, System, 0.0, 60.0, "turn-1", Some("x")),
            segment(3, System, 60.0, 120.0, "turn-2", Some("x")),
        ]
    );
}

#[test]
fn a_seam_that_cannot_be_decoded_whole_keeps_every_piece() {
    let input = vec![
        spoken(1, 25.0, 30.0, "x"),
        spoken(2, 30.0, 45.0, "x"),
        spoken(3, 60.0, 62.0, "y"),
    ];
    let accepts: fn(usize) -> Result<String, Failure> = |_| Ok("joined".to_owned());
    let refuses: fn(usize) -> Result<String, Failure> = |_| Err(provider_failure("decoder-failed"));
    let hears_nothing: fn(usize) -> Result<String, Failure> = |_| Ok(" ".to_owned());
    for (archives, decode, decoded) in [
        (vec![(System, 35)], accepts, 0),
        (vec![(System, 20)], accepts, 0),
        (vec![(Microphone, 90)], accepts, 0),
        (vec![(System, 90)], refuses, 1),
        (vec![(System, 90)], hears_nothing, 1),
    ] {
        let mut host = Host::new(&archives);
        host.decode = decode;
        assert_eq!(repair(&mut host, input.clone()), input, "{archives:?}");
        assert_eq!(host.decoded_samples.len(), decoded, "{archives:?}");
    }
}
