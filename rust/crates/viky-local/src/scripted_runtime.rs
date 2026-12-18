use std::cell::RefCell;
use std::ffi::{CStr, c_char, c_void};
use std::path::{Path, PathBuf};
use std::ptr::{self, NonNull};
use std::sync::atomic::{AtomicU32, Ordering};
use std::{env, fs, process, slice};

use crate::bindings::{
    Api, GeneratedAudio, GenerationConfig, NativeRecognizer, NativeStream, NativeSynthesizer,
    ProgressCallback, RecognitionResultHead, RecognizerConfig, SynthesizerConfig,
};
use crate::runtime::Runtime;

#[derive(Clone)]
pub(crate) struct Script {
    pub(crate) accepts_model: bool,
    pub(crate) returns_result: bool,
    pub(crate) speakers: i32,
    pub(crate) speech: Option<Vec<f32>>,
    pub(crate) speech_rate: i32,
}

impl Default for Script {
    fn default() -> Self {
        Self {
            accepts_model: true,
            returns_result: true,
            speakers: 2,
            speech: Some(vec![0.5]),
            speech_rate: 24_000,
        }
    }
}

thread_local! {
    static SCRIPT: RefCell<Script> = RefCell::new(Script::default());
    static CALLS: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
}

pub(crate) fn scripted(script: Script) -> Runtime {
    SCRIPT.set(script);
    CALLS.set(Vec::new());
    Runtime::scripted(Api {
        create_recognizer,
        destroy_recognizer,
        create_stream,
        destroy_stream,
        accept_waveform,
        decode_stream,
        stream_result,
        destroy_result,
        create_synthesizer,
        destroy_synthesizer,
        speaker_count,
        generate,
        destroy_audio,
    })
}

pub(crate) fn calls() -> Vec<String> {
    CALLS.with_borrow(Clone::clone)
}

fn record(call: impl Into<String>) {
    CALLS.with_borrow_mut(|calls| calls.push(call.into()));
}

fn accepted<T>() -> *const T {
    if SCRIPT.with_borrow(|script| script.accepts_model) {
        NonNull::dangling().as_ptr()
    } else {
        ptr::null()
    }
}

unsafe fn text(value: *const c_char) -> String {
    unsafe { CStr::from_ptr(value) }
        .to_string_lossy()
        .into_owned()
}

unsafe fn file_names<const N: usize>(paths: [*const c_char; N]) -> String {
    paths
        .map(|path| {
            let path = PathBuf::from(unsafe { text(path) });
            path.file_name()
                .map(|name| name.to_string_lossy().into_owned())
                .unwrap_or_default()
        })
        .join(" ")
}

unsafe extern "C-unwind" fn create_recognizer(
    config: *const RecognizerConfig,
) -> *const NativeRecognizer {
    let model = unsafe { &(*config).model };
    let files = unsafe {
        file_names([
            model.transducer.encoder,
            model.transducer.decoder,
            model.transducer.joiner,
            model.tokens,
        ])
    };
    let (provider, kind) = unsafe { (text(model.provider), text(model.model_type)) };
    record(format!("create_recognizer {provider} {kind} {files}"));
    accepted()
}

unsafe extern "C-unwind" fn destroy_recognizer(_: *const NativeRecognizer) {
    record("destroy_recognizer");
}

unsafe extern "C-unwind" fn create_stream(_: *const NativeRecognizer) -> *const NativeStream {
    record("create_stream");
    NonNull::dangling().as_ptr()
}

unsafe extern "C-unwind" fn destroy_stream(_: *const NativeStream) {
    record("destroy_stream");
}

unsafe extern "C-unwind" fn accept_waveform(
    _: *const NativeStream,
    sample_rate: i32,
    samples: *const f32,
    count: i32,
) {
    let samples = unsafe { slice::from_raw_parts(samples, count as usize) };
    let heard = samples
        .iter()
        .rposition(|sample| *sample != 0.0)
        .map_or(0, |last| last + 1);
    let silence = samples.len() - heard;
    record(format!(
        "accept_waveform {sample_rate} heard={heard} silence={silence}"
    ));
}

unsafe extern "C-unwind" fn decode_stream(_: *const NativeRecognizer, _: *const NativeStream) {
    record("decode_stream");
}

unsafe extern "C-unwind" fn stream_result(_: *const NativeStream) -> *const RecognitionResultHead {
    record("stream_result");
    if !SCRIPT.with_borrow(|script| script.returns_result) {
        return ptr::null();
    }
    Box::into_raw(Box::new(RecognitionResultHead {
        text: c"ask not what".as_ptr(),
        timestamps: ptr::null(),
        count: 0,
        tokens: ptr::null(),
        tokens_by_index: ptr::null(),
        json: ptr::null(),
        language: c"en".as_ptr(),
    }))
}

unsafe extern "C-unwind" fn destroy_result(result: *const RecognitionResultHead) {
    record("destroy_result");
    drop(unsafe { Box::from_raw(result.cast_mut()) });
}

unsafe extern "C-unwind" fn create_synthesizer(
    config: *const SynthesizerConfig,
) -> *const NativeSynthesizer {
    let model = unsafe { &(*config).model };
    let files = unsafe {
        file_names([
            model.kokoro.model,
            model.kokoro.voices,
            model.kokoro.tokens,
            model.kokoro.lexicon,
        ])
    };
    let provider = unsafe { text(model.provider) };
    record(format!("create_synthesizer {provider} {files}"));
    accepted()
}

unsafe extern "C-unwind" fn destroy_synthesizer(_: *const NativeSynthesizer) {
    record("destroy_synthesizer");
}

unsafe extern "C-unwind" fn speaker_count(_: *const NativeSynthesizer) -> i32 {
    record("speaker_count");
    SCRIPT.with_borrow(|script| script.speakers)
}

unsafe extern "C-unwind" fn generate(
    _: *const NativeSynthesizer,
    spoken: *const c_char,
    config: *const GenerationConfig,
    _: ProgressCallback,
    _: *mut c_void,
) -> *const GeneratedAudio {
    let speaker = unsafe { (*config).speaker };
    let spoken = unsafe { text(spoken) };
    record(format!("generate speaker={speaker} {spoken}"));
    let script = SCRIPT.with_borrow(Clone::clone);
    let Some(speech) = script.speech else {
        return ptr::null();
    };
    let count = speech.len() as i32;
    Box::into_raw(Box::new(GeneratedAudio {
        samples: Box::into_raw(speech.into_boxed_slice()).cast::<f32>(),
        count,
        sample_rate: script.speech_rate,
    }))
}

unsafe extern "C-unwind" fn destroy_audio(audio: *const GeneratedAudio) {
    record("destroy_audio");
    let audio = unsafe { Box::from_raw(audio.cast_mut()) };
    let samples = ptr::slice_from_raw_parts_mut(audio.samples.cast_mut(), audio.count as usize);
    drop(unsafe { Box::from_raw(samples) });
}

pub(crate) struct ModelDirectory {
    path: PathBuf,
}

impl ModelDirectory {
    pub(crate) fn empty() -> Self {
        static CREATED: AtomicU32 = AtomicU32::new(0);
        let name = format!(
            "viky-local-{}-{}",
            process::id(),
            CREATED.fetch_add(1, Ordering::Relaxed)
        );
        let path = env::temp_dir().join(name);
        fs::create_dir(&path).unwrap();
        Self { path }
    }

    pub(crate) fn parakeet() -> Self {
        let directory = Self::empty();
        for name in [
            "encoder.int8.onnx",
            "decoder.int8.onnx",
            "joiner.int8.onnx",
            "tokens.txt",
        ] {
            directory.write(name, b"synthetic");
        }
        directory
    }

    pub(crate) fn kokoro() -> Self {
        let directory = Self::empty();
        for name in ["model.onnx", "voices.bin", "tokens.txt"] {
            directory.write(name, b"synthetic");
        }
        directory.write("lexicon-en-us.txt", b"hello h e l o\nworld w o l d\n");
        directory
    }

    pub(crate) fn path(&self) -> &Path {
        &self.path
    }

    pub(crate) fn write(&self, name: &str, contents: &[u8]) {
        let path = self.path.join(name);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(path, contents).unwrap();
    }

    pub(crate) fn remove(&self, name: &str) {
        fs::remove_file(self.path.join(name)).unwrap();
    }
}

impl Drop for ModelDirectory {
    fn drop(&mut self) {
        if let Err(error) = fs::remove_dir_all(&self.path) {
            eprintln!("could not remove {}: {error}", self.path.display());
        }
    }
}
