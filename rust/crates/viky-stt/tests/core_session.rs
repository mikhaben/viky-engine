#![forbid(unsafe_code)]

use std::collections::VecDeque;

use viky_core::{
    Capabilities, ChunkStats, Effect, EngineEvent, EngineFailure, FailureKind, HostTime, Input,
    InputKind, ModuleKind, OperationId, Session, SessionPolicy, SttMode, TranscriptSegment,
    TranscriptState, TurnId, TurnOrigin, TurnTiming, WordTiming,
};
use viky_stt::{
    AttemptId, AttemptOutcome, BlankRecovery, CloudEffect, CloudRoute, CloudTake, CloudTakeOptions,
    Completion, DecodeOutcome, Hints, HintsSnapshot, HttpResponse, JoinStyle, LanguageSupport,
    NativeDecode, NativeWord, Segment, SegmentOutcome, SpeechEvidence, StreamingEffect,
    StreamingTake, StreamingTakeOptions, Transcript, WireDescriptor, code,
};

const RATE: f64 = 16_000.0;
const SECOND: usize = 16_000;
const TURN: TurnId = TurnId(1);

struct Host {
    session: Session,
    milliseconds: u64,
}

impl Host {
    fn new(stt: SttMode) -> Self {
        let capabilities = Capabilities {
            audio_input: true,
            stt: Some(stt),
            ..Capabilities::default()
        };
        Self {
            session: Session::new(capabilities, SessionPolicy::default())
                .expect("the default policy is valid"),
            milliseconds: 0,
        }
    }

    fn send(&mut self, kind: InputKind) -> Vec<Effect> {
        self.session
            .step(Input {
                at: HostTime {
                    nanoseconds: self.milliseconds * 1_000_000,
                },
                kind,
            })
            .expect("the session is open")
    }

    fn start(&mut self) -> Vec<Effect> {
        self.send(InputKind::StartTurn {
            origin: TurnOrigin::Human,
            transcribe: true,
        })
    }

    fn hear(&mut self, started: &[Effect], samples: &[f32]) {
        let capture = started
            .iter()
            .find_map(|effect| match effect {
                Effect::StartCapture { capture } => Some(*capture),
                _ => None,
            })
            .expect("the turn started capture");
        self.send(InputKind::Audio {
            capture,
            stats: ChunkStats::measure(samples),
        });
    }

    fn settle(&mut self, stt: OperationId, completion: Completion) -> EngineEvent {
        let mut effects = Vec::new();
        match completion {
            Completion::Transcribed(heard) => match heard.try_into() {
                Ok(transcript) => {
                    effects.extend(self.send(InputKind::SttResult { stt, transcript }));
                    effects.extend(self.send(InputKind::SttEnded { stt }));
                }
                Err(failure) => effects.extend(self.send(InputKind::SttFailed { stt, failure })),
            },
            Completion::Failed(failure) => effects.extend(self.send(InputKind::SttFailed {
                stt,
                failure: failure.into(),
            })),
            Completion::Cancelled => effects.extend(self.send(InputKind::SttCancelled { stt })),
        }
        effects
            .into_iter()
            .find_map(|effect| match effect {
                Effect::Emit(
                    event @ (EngineEvent::TurnCompleted { .. }
                    | EngineEvent::TurnFailed { .. }
                    | EngineEvent::TurnCancelled { .. }),
                ) => Some(event),
                _ => None,
            })
            .expect("the turn settled")
    }
}

fn recognition(effects: &[Effect]) -> OperationId {
    effects
        .iter()
        .find_map(|effect| match effect {
            Effect::BeginBatchStt { stt } | Effect::BeginStreamingStt { stt } => Some(*stt),
            _ => None,
        })
        .expect("the session began recognition")
}

fn batch_turn(samples: &[f32]) -> (Host, OperationId) {
    let mut host = Host::new(SttMode::Batch);
    let started = host.start();
    host.hear(&started, samples);
    host.milliseconds = 1_000;
    let stt = recognition(&host.send(InputKind::StopTurn));
    host.milliseconds = 1_250;
    (host, stt)
}

fn upload(samples: &[f32], mut answer: impl FnMut(AttemptId) -> AttemptOutcome) -> Completion {
    let descriptor = WireDescriptor {
        segment_seconds: 10.0,
        ..WireDescriptor::custom()
    };
    let route = CloudRoute::open_ai_compatible(descriptor, Some("https://stt.example.test"), "m")
        .expect("the base URL is valid");
    let (mut take, effects) = CloudTake::start(
        route,
        HintsSnapshot::freeze(&Hints::default()),
        samples,
        RATE,
        CloudTakeOptions {
            credential_available: true,
            ..CloudTakeOptions::default()
        },
    )
    .expect("the take is admissible");
    let mut pending = VecDeque::from(effects);
    while let Some(effect) = pending.pop_front() {
        match effect {
            CloudEffect::Encode { attempt, .. } => {
                pending.extend(take.on_encoded(attempt, Ok(1_000)));
            }
            CloudEffect::Send { attempt, .. } => pending.extend(take.on_outcome(
                attempt,
                answer(attempt),
                &SpeechEvidence::Unavailable,
                0.0,
            )),
            CloudEffect::Finish(completion) => return completion,
            CloudEffect::Wait { .. } => panic!("no answer in this test permits a retry"),
            CloudEffect::Abort { .. } | CloudEffect::ReleasePayload { .. } => {}
        }
    }
    panic!("the take never finished");
}

fn unavailable() -> AttemptOutcome {
    AttemptOutcome::Response(HttpResponse {
        status: 503,
        retry_after: Some("120".to_owned()),
        received_at_unix_seconds: 0.0,
        body: br#"{"message":"maintenance"}"#.to_vec(),
    })
}

fn maintenance() -> EngineFailure {
    EngineFailure {
        module: ModuleKind::Stt,
        kind: FailureKind::Recoverable,
        code: "http-503".to_owned(),
        message: "maintenance".to_owned(),
        underlying: Some(r#"{"message":"maintenance"}"#.to_owned()),
        retry_after_seconds: Some(120.0),
        retryable: Some(true),
    }
}

#[test]
fn a_cloud_take_completes_a_turn_with_the_result_of_every_part() {
    let mut samples = vec![0.5; 29 * SECOND];
    samples[9 * SECOND..20 * SECOND].fill(0.0);
    let (mut host, stt) = batch_turn(&samples);

    let completion = upload(&samples, |attempt| match attempt.part {
        0 => AttemptOutcome::Accepted {
            body: br#"{"text":"hello","language":"en"}"#.to_vec(),
        },
        _ => unavailable(),
    });
    let Completion::Transcribed(Transcript {
        segments: Some(heard),
        ..
    }) = completion.clone()
    else {
        panic!("the take did not return parts: {completion:?}");
    };
    let part = |index: usize| TranscriptSegment {
        index: index as i64,
        start: heard[index].start_seconds,
        end: heard[index].end_seconds,
        text: String::new(),
        failure: None,
        skipped_silent: false,
    };
    let expected = vec![
        TranscriptSegment {
            text: "hello".to_owned(),
            ..part(0)
        },
        TranscriptSegment {
            skipped_silent: true,
            ..part(1)
        },
        TranscriptSegment {
            failure: Some(maintenance()),
            ..part(2)
        },
    ];

    let EngineEvent::TurnCompleted {
        turn,
        transcript,
        timing,
    } = host.settle(stt, completion)
    else {
        panic!("the turn did not complete");
    };
    assert_eq!(turn, TURN);
    assert_eq!(transcript.state, TranscriptState::Final);
    assert_eq!(transcript.language.as_deref(), Some("en"));
    assert_eq!((transcript.confidence, transcript.words), (None, None));
    assert_eq!(transcript.segments, Some(expected));
    assert_eq!(
        timing,
        TurnTiming {
            capture_ms: Some(1_000.0),
            stt_ms: Some(250.0),
        }
    );
}

#[test]
fn a_provider_failure_fails_the_turn_with_its_retry_details() {
    let samples = vec![0.5; SECOND];
    let (mut host, stt) = batch_turn(&samples);
    let failed = host.settle(stt, upload(&samples, |_| unavailable()));
    assert_eq!(
        failed,
        EngineEvent::TurnFailed {
            turn: TURN,
            failure: maintenance(),
            timing: TurnTiming {
                capture_ms: Some(1_000.0),
                stt_ms: Some(250.0),
            },
        }
    );
}

struct Stream {
    host: Host,
    stt: OperationId,
    take: StreamingTake,
    partials: Vec<(String, TranscriptState)>,
}

impl Stream {
    fn run(&mut self, effects: Vec<StreamingEffect>) -> Option<EngineEvent> {
        let mut pending = VecDeque::from(effects);
        while let Some(effect) = pending.pop_front() {
            match effect {
                StreamingEffect::Decode { token, samples, .. } => {
                    pending.extend(self.take.on_decoded(
                        token,
                        decoded(samples.start),
                        &SpeechEvidence::Unavailable,
                    ));
                }
                StreamingEffect::Update(heard) => self.publish(heard),
                StreamingEffect::Finish(completion) => {
                    return Some(self.host.settle(self.stt, completion));
                }
                StreamingEffect::AbortDecode { .. } | StreamingEffect::DiscardAudio { .. } => {}
            }
        }
        None
    }

    fn publish(&mut self, heard: Transcript) {
        let transcript = heard.try_into().expect("an update has no segment indexes");
        let effects = self.host.send(InputKind::SttResult {
            stt: self.stt,
            transcript,
        });
        for effect in effects {
            if let Effect::Emit(EngineEvent::SttPartial {
                text,
                state,
                language,
                ..
            }) = effect
            {
                assert_eq!(language.as_deref(), Some("en"));
                self.partials.push((text, state));
            }
        }
    }
}

const SPOKEN: [&str; 5] = ["One.", "Two.", "Three.", "Four.", "Five."];

fn decoded(window_start: usize) -> DecodeOutcome {
    let offset = window_start as f64 / RATE;
    let words: Vec<NativeWord> = SPOKEN
        .iter()
        .enumerate()
        .map(|(index, word)| (*word, index as f64 * 0.125))
        .filter(|(_, start)| *start >= offset)
        .map(|(word, start)| NativeWord {
            text: word.to_owned(),
            start_seconds: start - offset,
            end_seconds: Some(start + 0.125 - offset),
            confidence: Some(0.75),
        })
        .collect();
    let text: Vec<&str> = words.iter().map(|word| word.text.as_str()).collect();
    DecodeOutcome::Decoded(NativeDecode {
        text: text.join(" "),
        confidence: Some(0.75),
        words: Some(words),
        ..NativeDecode::default()
    })
}

#[test]
fn a_streaming_take_publishes_partials_and_completes_with_word_timings() {
    let mut host = Host::new(SttMode::Streaming);
    let started = host.start();
    let stt = recognition(&started);
    let hints = HintsSnapshot::freeze(&Hints {
        language: Some("en".to_owned()),
        ..Hints::default()
    });
    let options = StreamingTakeOptions {
        languages: LanguageSupport::any(),
        join: JoinStyle::default(),
        blank_recovery: BlankRecovery::default(),
    };
    let take = StreamingTake::start(&hints, RATE, options).expect("the take is admissible");
    let mut stream = Stream {
        host,
        stt,
        take,
        partials: Vec::new(),
    };
    for _ in 0..3 {
        stream.host.hear(&started, &vec![0.5; SECOND]);
        let effects = stream.take.on_audio(SECOND);
        assert_eq!(stream.run(effects), None);
    }
    let states: Vec<TranscriptState> = stream.partials.iter().map(|(_, state)| *state).collect();
    assert_eq!(
        states,
        [
            TranscriptState::Preview,
            TranscriptState::Preview,
            TranscriptState::Locked
        ]
    );
    assert_eq!(stream.partials[0].0, SPOKEN.join(" "));

    stream.host.milliseconds = 3_000;
    stream.host.send(InputKind::StopTurn);
    stream.host.milliseconds = 3_100;
    let effects = stream.take.end_audio();
    let Some(EngineEvent::TurnCompleted { transcript, .. }) = stream.run(effects) else {
        panic!("the turn did not complete");
    };
    assert_eq!(transcript.text, SPOKEN.join(" "));
    assert_eq!(transcript.confidence, Some(0.75));
    let expected: Vec<WordTiming> = SPOKEN
        .iter()
        .enumerate()
        .map(|(index, word)| WordTiming {
            word: (*word).to_owned(),
            start: index as f64 * 0.125,
            end: (index + 1) as f64 * 0.125,
        })
        .collect();
    assert_eq!(transcript.words, Some(expected));
    assert_eq!(transcript.segments, None);
}

#[test]
fn a_segment_index_the_session_cannot_hold_fails_the_turn() {
    let (mut host, stt) = batch_turn(&vec![0.5; SECOND]);
    let heard = Transcript {
        text: "hello".to_owned(),
        state: viky_stt::TranscriptState::Final,
        language: None,
        confidence: None,
        words: None,
        segments: Some(vec![Segment {
            index: usize::MAX,
            start_seconds: 0.0,
            end_seconds: 1.0,
            outcome: SegmentOutcome::SkippedSilent,
        }]),
    };
    let EngineEvent::TurnFailed { failure, .. } = host.settle(stt, Completion::Transcribed(heard))
    else {
        panic!("the turn did not fail");
    };
    assert_eq!(failure.code, code::SEGMENT_INDEX_OUT_OF_RANGE);
    assert!(failure.message.contains(&usize::MAX.to_string()));
}
