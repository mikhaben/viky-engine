# viky-stt

Decides how a recognition take runs. The host performs inference, uploads and socket I/O.

## Drive a viky-core session

viky-stt has no dependencies by default. The `core` feature adds viky-core and the conversions
between the two crates, so a Rust host can pass a take's result to its session:

```toml
viky-stt = { path = "crates/viky-stt", features = ["core"] }
```

```rust
use viky_core::{InputKind, OperationId};
use viky_stt::Completion;

fn session_inputs(stt: OperationId, completion: Completion) -> Vec<InputKind> {
    match completion {
        Completion::Transcribed(heard) => match heard.try_into() {
            Ok(transcript) => vec![
                InputKind::SttResult { stt, transcript },
                InputKind::SttEnded { stt },
            ],
            Err(failure) => vec![InputKind::SttFailed { stt, failure }],
        },
        Completion::Failed(failure) => vec![InputKind::SttFailed {
            stt,
            failure: failure.into(),
        }],
        Completion::Cancelled => vec![InputKind::SttCancelled { stt }],
    }
}
```

Send each streaming `Update` transcript as its own `SttResult`, without `SttEnded`.

- A transcript converts with `TryFrom`. A segment index above `i64::MAX` returns the failure
  `stt-segment-index-out-of-range`.
- Core segments have no language. Read the language of each part before converting. The language of
  the whole transcript is kept.

viky-tts and viky-meeting have the same feature. It converts their failures to and from
`EngineFailure`, and viky-tts also accepts a core `HostTime`, so one clock can stamp both.
