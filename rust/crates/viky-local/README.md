# viky-local

Transcribes 16 kHz mono speech with Parakeet and speaks English text with Kokoro, offline on the CPU.
Both run in one sherpa-onnx 2.0.1 shared library that the host installs. The crate opens that library
at runtime and has no Cargo dependencies.

## Use

1. `Runtime::load(path)` opens the shared library by its path. It refuses a library that does not
   report version 2.0.1, because the native structures match only that version.
2. `Recognizer::load(&runtime, &files)`, then `transcribe(samples, sample_rate, trailing_silence_samples)`.
   The minimum length applies to the take itself. Pass the trailing silence length separately.
3. `Synthesizer::load(&runtime, &files)`, then `synthesize(text, speaker)` with a zero-based
   speaker index below `speaker_count()`.

Loading and inference block the calling thread. A failure carries a stable `code()`.
Failure messages name files without their directory and count words instead of repeating them. The
full path, the system loader's reason and the words stay in the fields, so treat `{:?}` output as
private.

## Contracts

| Subject | Guarantee |
| --- | --- |
| Library lifetime | A loaded library stays mapped until the process ends, so a recognizer or synthesizer may outlive its `Runtime`. |
| Model lifetime | Dropping a recognizer or synthesizer frees its native model. Each stream, result and audio buffer is freed before the call returns, also on failure. |
| Threads | A recognizer or synthesizer may move between threads. `&mut self` keeps calls on one model sequential. |
| Text | Text is refused when the lexicon lacks any of its words, and the failure's `words` field lists them. The runtime would skip them without an error. Digits, quoted words and brackets need rewriting by the caller. |
| Transcript | The text is returned as decoded, also when it is empty. The caller decides whether an empty transcript is a failure. |

sherpa-onnx ends the whole process when model files do not belong together, for example a voices file
of the wrong size. Check the files against known hashes before loading them, as `Fixture::open` does.

## Fixture directory

From `rust/`, enable the CLI's optional `local` feature and pass an absolute path to the
preseeded fixture. The command reads the directory in place and uses speaker index zero and
one second of recognizer padding.

```sh
cargo run --quiet --locked -p viky-cli --features local -- local /absolute/path/to/fixture
```

```text
SHA256SUMS
expected.txt
recording.wav
runtime/     libsherpa-onnx-c-api.dylib, libsherpa-onnx-c-api.so or sherpa-onnx-c-api.dll,
             with the libraries it needs beside it
parakeet/    encoder.int8.onnx decoder.int8.onnx joiner.int8.onnx tokens.txt
kokoro/      model.onnx voices.bin tokens.txt lexicon-en-us.txt
```

- `SHA256SUMS` has one `sha256sum` line per file, with paths relative to the directory. It must list
  every file above and everything in `runtime/`. Each listed file is hashed before anything is loaded.
- `recording.wav` is 16-bit PCM, mono, 16 kHz.
- `expected.txt` has these four keys and no others:

```text
spoken_words = the exact words in the recording
language = en
reference_text = Words to speak.
speech_sample_rate = 24000
```

Words are compared without case or punctuation. Take the checksums from the approved sources and the
words from the recording itself, never from this program's output. The language is compared only when
the runtime reports one.

The CLI reports relative asset paths, checksums and counts. It changes into the fixture directory
before loading the runtime so the native library receives relative model paths. Native diagnostics
can include words from `reference_text` and other runtime details. Use approved non-private fixtures,
keep the directory name out of shared logs and review native diagnostics before sharing them.
`--quiet` suppresses Cargo's command echo.
