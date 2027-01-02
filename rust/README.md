# Viky Engine for Rust

Import only the crates your program needs:

| To | Import | Also brings in |
| --- | --- | --- |
| Transcribe with TinyASR, finished or live | `viky-tinyasr`, `viky-stt` | `flate2` |
| Download, verify and remove TinyASR packs | `viky-tinyasr` with the `install` feature | `sha2`, `viky-models` |
| Write your own recognition engine, or push audio to one | `viky-stt` | nothing |
| Record a microphone on macOS or Linux | `viky-mic`, `viky-audio` | `cpal`, `viky-pcm` |
| Convert audio to mono 16 kHz | `viky-pcm` | `rubato` |
| Arbitrate one input between features, trim pauses, detect speech | `viky-audio` | nothing |
| Run dictation turns with speech output | `viky-core`, plus `viky-stt` and `viky-tts` with the `core` feature | nothing |
| Replay meetings with separate lanes and speaker labels | `viky-meeting` | nothing |

`viky-ffi` is the C bridge for Swift. Rust programs cannot depend on it.

```toml
viky-stt = { git = "https://github.com/mikhaben/viky-engine", rev = "<commit>" }
viky-tinyasr = { git = "https://github.com/mikhaben/viky-engine", rev = "<commit>" }
```

```rust
use std::path::Path;

use viky_stt::{Failure, Hints, HintsSnapshot, Pcm, SttEngine};
use viky_tinyasr::{Directory, TinyAsr, catalog};

fn transcribe(pack_folder: &Path, mono: &[f32]) -> Result<String, Failure> {
    let pack = &catalog()[0];
    let engine = TinyAsr::new(Directory::new(pack, pack_folder), &[pack])?;
    let hints = HintsSnapshot::freeze(&Hints::default());
    let audio = Pcm { mono, rate_hz: 16_000 };
    Ok(engine.transcribe(audio, hints, &|| false)?.text)
}
```

`viky-tinyasr` needs Rust 1.89. The other crates in the table need Rust 1.88. None of them needs
an async runtime or opens a network connection.

## TinyASR

- **Language.** With no language hint, TinyASR chooses among the languages of the packs you pass to
  `TinyAsr::new`. A fixed language, or a single pack language, skips that step. An unknown language
  is an error.
- **Live text.** Call `live` on a thread you own, or let `LiveWorker` own it. Push audio with
  `try_push`, show `take_preview` and call `finish` for the final text. With automatic language
  choice, text starts after about one second of speech. Each preview replaces the one before it.
- **Full queue.** `try_push` returns your samples with the limit, the used amount and the request.
  Push them again later. The engine never drops audio on its own.
- **Memory.** One speech model stays loaded between takes. Call `unload` to free it.

## TinyASR packs

`PackStore` installs packs below one folder. You supply the download by implementing `Fetch`, so
your program keeps its own HTTP client, proxy and limits.

- An install is checked against the published SHA-256 before it appears. A cancelled or failed
  install leaves no pack.
- Packs share two common files through hard links. A volume without hard links gets copies.
- `remove` fails while `prepare` or a take is using the pack, including a live take that is still
  choosing its language. Finish or cancel the take, then remove the pack. `unload` only frees memory.
- Let one process change a folder at a time. A lease protects a pack only inside its own process.

## Microphone

`Microphone::open` takes the default input or an exact one from `inputs()`. It implements
`AudioSource`, so a file or a phone stream can take its place.

- Call `read` from a worker thread. `Pending` means no audio has arrived yet. After `stop`, keep
  reading until `End` to get the last audio.
- A chosen device that is not connected is an error. Recording never moves to another device.
- If you read too slowly, the take ends with an error that names the limit, the used frames and the
  request. You still get everything recorded before it. Pass a larger `capacity_frames` to allow
  longer pauses between reads.
- On macOS the app needs its own microphone permission text. On Linux, building needs
  `libasound2-dev` and `pkg-config`. The other crates build without them.
