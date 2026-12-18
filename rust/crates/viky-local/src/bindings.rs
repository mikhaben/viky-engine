use std::ffi::{CStr, c_char, c_void};
use std::mem::{self, MaybeUninit};
use std::ptr::NonNull;

use crate::library::ResidentLibrary;

#[repr(C)]
pub(crate) struct NativeRecognizer {
    _opaque: [u8; 0],
}

#[repr(C)]
pub(crate) struct NativeStream {
    _opaque: [u8; 0],
}

#[repr(C)]
pub(crate) struct NativeSynthesizer {
    _opaque: [u8; 0],
}

#[repr(C)]
pub(crate) struct SingleModel {
    pub(crate) model: *const c_char,
}

#[repr(C)]
pub(crate) struct FeatureConfig {
    pub(crate) sample_rate: i32,
    pub(crate) feature_dim: i32,
}

#[repr(C)]
pub(crate) struct TransducerConfig {
    pub(crate) encoder: *const c_char,
    pub(crate) decoder: *const c_char,
    pub(crate) joiner: *const c_char,
}

#[repr(C)]
pub(crate) struct WhisperConfig {
    pub(crate) encoder: *const c_char,
    pub(crate) decoder: *const c_char,
    pub(crate) language: *const c_char,
    pub(crate) task: *const c_char,
    pub(crate) tail_paddings: i32,
    pub(crate) enable_token_timestamps: i32,
    pub(crate) enable_segment_timestamps: i32,
}

#[repr(C)]
pub(crate) struct SenseVoiceConfig {
    pub(crate) model: *const c_char,
    pub(crate) language: *const c_char,
    pub(crate) use_itn: i32,
}

#[repr(C)]
pub(crate) struct MoonshineConfig {
    pub(crate) preprocessor: *const c_char,
    pub(crate) encoder: *const c_char,
    pub(crate) uncached_decoder: *const c_char,
    pub(crate) cached_decoder: *const c_char,
    pub(crate) merged_decoder: *const c_char,
}

#[repr(C)]
pub(crate) struct FireRedAsrConfig {
    pub(crate) encoder: *const c_char,
    pub(crate) decoder: *const c_char,
}

#[repr(C)]
pub(crate) struct CanaryConfig {
    pub(crate) encoder: *const c_char,
    pub(crate) decoder: *const c_char,
    pub(crate) source_language: *const c_char,
    pub(crate) target_language: *const c_char,
    pub(crate) use_punctuation: i32,
}

#[repr(C)]
pub(crate) struct FunAsrNanoConfig {
    pub(crate) encoder_adaptor: *const c_char,
    pub(crate) llm: *const c_char,
    pub(crate) embedding: *const c_char,
    pub(crate) tokenizer: *const c_char,
    pub(crate) system_prompt: *const c_char,
    pub(crate) user_prompt: *const c_char,
    pub(crate) max_new_tokens: i32,
    pub(crate) temperature: f32,
    pub(crate) top_p: f32,
    pub(crate) seed: i32,
    pub(crate) language: *const c_char,
    pub(crate) use_itn: i32,
    pub(crate) hotwords: *const c_char,
}

#[repr(C)]
pub(crate) struct Qwen3AsrConfig {
    pub(crate) conv_frontend: *const c_char,
    pub(crate) encoder: *const c_char,
    pub(crate) decoder: *const c_char,
    pub(crate) tokenizer: *const c_char,
    pub(crate) max_total_len: i32,
    pub(crate) max_new_tokens: i32,
    pub(crate) temperature: f32,
    pub(crate) top_p: f32,
    pub(crate) seed: i32,
    pub(crate) hotwords: *const c_char,
}

#[repr(C)]
pub(crate) struct CohereTranscribeConfig {
    pub(crate) encoder: *const c_char,
    pub(crate) decoder: *const c_char,
    pub(crate) language: *const c_char,
    pub(crate) use_punctuation: i32,
    pub(crate) use_itn: i32,
}

#[repr(C)]
pub(crate) struct RecognizerModelConfig {
    pub(crate) transducer: TransducerConfig,
    pub(crate) paraformer: SingleModel,
    pub(crate) nemo_ctc: SingleModel,
    pub(crate) whisper: WhisperConfig,
    pub(crate) tdnn: SingleModel,
    pub(crate) tokens: *const c_char,
    pub(crate) num_threads: i32,
    pub(crate) debug: i32,
    pub(crate) provider: *const c_char,
    pub(crate) model_type: *const c_char,
    pub(crate) modeling_unit: *const c_char,
    pub(crate) bpe_vocab: *const c_char,
    pub(crate) telespeech_ctc: *const c_char,
    pub(crate) sense_voice: SenseVoiceConfig,
    pub(crate) moonshine: MoonshineConfig,
    pub(crate) fire_red_asr: FireRedAsrConfig,
    pub(crate) dolphin: SingleModel,
    pub(crate) zipformer_ctc: SingleModel,
    pub(crate) canary: CanaryConfig,
    pub(crate) wenet_ctc: SingleModel,
    pub(crate) omnilingual: SingleModel,
    pub(crate) medasr: SingleModel,
    pub(crate) funasr_nano: FunAsrNanoConfig,
    pub(crate) fire_red_asr_ctc: SingleModel,
    pub(crate) qwen3_asr: Qwen3AsrConfig,
    pub(crate) cohere_transcribe: CohereTranscribeConfig,
}

#[repr(C)]
pub(crate) struct LanguageModelConfig {
    pub(crate) model: *const c_char,
    pub(crate) scale: f32,
}

#[repr(C)]
pub(crate) struct HomophoneReplacerConfig {
    pub(crate) dict_dir: *const c_char,
    pub(crate) lexicon: *const c_char,
    pub(crate) rule_fsts: *const c_char,
}

#[repr(C)]
pub(crate) struct CtcFstDecoderConfig {
    pub(crate) graph: *const c_char,
    pub(crate) max_active: i32,
}

#[repr(C)]
pub(crate) struct RecognizerConfig {
    pub(crate) features: FeatureConfig,
    pub(crate) model: RecognizerModelConfig,
    pub(crate) language_model: LanguageModelConfig,
    pub(crate) decoding_method: *const c_char,
    pub(crate) max_active_paths: i32,
    pub(crate) hotwords_file: *const c_char,
    pub(crate) hotwords_score: f32,
    pub(crate) rule_fsts: *const c_char,
    pub(crate) rule_fars: *const c_char,
    pub(crate) blank_penalty: f32,
    pub(crate) homophone_replacer: HomophoneReplacerConfig,
    pub(crate) ctc_fst_decoder: CtcFstDecoderConfig,
}

#[repr(C)]
pub(crate) struct RecognitionResultHead {
    pub(crate) text: *const c_char,
    pub(crate) timestamps: *const f32,
    pub(crate) count: i32,
    pub(crate) tokens: *const c_char,
    pub(crate) tokens_by_index: *const *const c_char,
    pub(crate) json: *const c_char,
    pub(crate) language: *const c_char,
}

#[repr(C)]
pub(crate) struct VitsConfig {
    pub(crate) model: *const c_char,
    pub(crate) lexicon: *const c_char,
    pub(crate) tokens: *const c_char,
    pub(crate) data_dir: *const c_char,
    pub(crate) noise_scale: f32,
    pub(crate) noise_scale_w: f32,
    pub(crate) length_scale: f32,
    pub(crate) dict_dir: *const c_char,
}

#[repr(C)]
pub(crate) struct MatchaConfig {
    pub(crate) acoustic_model: *const c_char,
    pub(crate) vocoder: *const c_char,
    pub(crate) lexicon: *const c_char,
    pub(crate) tokens: *const c_char,
    pub(crate) data_dir: *const c_char,
    pub(crate) noise_scale: f32,
    pub(crate) length_scale: f32,
    pub(crate) dict_dir: *const c_char,
}

#[repr(C)]
pub(crate) struct KokoroConfig {
    pub(crate) model: *const c_char,
    pub(crate) voices: *const c_char,
    pub(crate) tokens: *const c_char,
    pub(crate) data_dir: *const c_char,
    pub(crate) length_scale: f32,
    pub(crate) dict_dir: *const c_char,
    pub(crate) lexicon: *const c_char,
    pub(crate) lang: *const c_char,
}

#[repr(C)]
pub(crate) struct KittenConfig {
    pub(crate) model: *const c_char,
    pub(crate) voices: *const c_char,
    pub(crate) tokens: *const c_char,
    pub(crate) data_dir: *const c_char,
    pub(crate) length_scale: f32,
    pub(crate) lexicon: *const c_char,
}

#[repr(C)]
pub(crate) struct ZipvoiceConfig {
    pub(crate) tokens: *const c_char,
    pub(crate) encoder: *const c_char,
    pub(crate) decoder: *const c_char,
    pub(crate) vocoder: *const c_char,
    pub(crate) data_dir: *const c_char,
    pub(crate) lexicon: *const c_char,
    pub(crate) feat_scale: f32,
    pub(crate) t_shift: f32,
    pub(crate) target_rms: f32,
    pub(crate) guidance_scale: f32,
}

#[repr(C)]
pub(crate) struct PocketConfig {
    pub(crate) lm_flow: *const c_char,
    pub(crate) lm_main: *const c_char,
    pub(crate) encoder: *const c_char,
    pub(crate) decoder: *const c_char,
    pub(crate) text_conditioner: *const c_char,
    pub(crate) vocab_json: *const c_char,
    pub(crate) token_scores_json: *const c_char,
    pub(crate) voice_embedding_cache_capacity: i32,
}

#[repr(C)]
pub(crate) struct SupertonicConfig {
    pub(crate) duration_predictor: *const c_char,
    pub(crate) text_encoder: *const c_char,
    pub(crate) vector_estimator: *const c_char,
    pub(crate) vocoder: *const c_char,
    pub(crate) tts_json: *const c_char,
    pub(crate) unicode_indexer: *const c_char,
    pub(crate) voice_style: *const c_char,
}

#[repr(C)]
pub(crate) struct SynthesizerModelConfig {
    pub(crate) vits: VitsConfig,
    pub(crate) num_threads: i32,
    pub(crate) debug: i32,
    pub(crate) provider: *const c_char,
    pub(crate) matcha: MatchaConfig,
    pub(crate) kokoro: KokoroConfig,
    pub(crate) kitten: KittenConfig,
    pub(crate) zipvoice: ZipvoiceConfig,
    pub(crate) pocket: PocketConfig,
    pub(crate) supertonic: SupertonicConfig,
}

#[repr(C)]
pub(crate) struct SynthesizerConfig {
    pub(crate) model: SynthesizerModelConfig,
    pub(crate) rule_fsts: *const c_char,
    pub(crate) max_num_sentences: i32,
    pub(crate) rule_fars: *const c_char,
    pub(crate) silence_scale: f32,
}

#[repr(C)]
pub(crate) struct GenerationConfig {
    pub(crate) silence_scale: f32,
    pub(crate) speed: f32,
    pub(crate) speaker: i32,
    pub(crate) reference_audio: *const f32,
    pub(crate) reference_audio_len: i32,
    pub(crate) reference_sample_rate: i32,
    pub(crate) reference_text: *const c_char,
    pub(crate) num_steps: i32,
    pub(crate) extra: *const c_char,
    pub(crate) phoneme_codepoints: *const i32,
    pub(crate) phoneme_codepoints_lens: *const i32,
    pub(crate) phoneme_codepoints_num_sentences: i32,
    pub(crate) tokens: *const *const c_char,
    pub(crate) tokens_lens: *const i32,
    pub(crate) tokens_num_sentences: i32,
}

#[repr(C)]
pub(crate) struct GeneratedAudio {
    pub(crate) samples: *const f32,
    pub(crate) count: i32,
    pub(crate) sample_rate: i32,
}

impl RecognizerConfig {
    pub(crate) fn zeroed() -> Self {
        unsafe { MaybeUninit::zeroed().assume_init() }
    }
}

impl SynthesizerConfig {
    pub(crate) fn zeroed() -> Self {
        unsafe { MaybeUninit::zeroed().assume_init() }
    }
}

impl GenerationConfig {
    pub(crate) fn zeroed() -> Self {
        unsafe { MaybeUninit::zeroed().assume_init() }
    }
}

pub(crate) type ProgressCallback =
    Option<unsafe extern "C-unwind" fn(*const f32, i32, f32, *mut c_void) -> i32>;

pub(crate) type VersionFunction = unsafe extern "C-unwind" fn() -> *const c_char;

#[derive(Clone, Copy, Debug)]
pub(crate) struct Api {
    pub(crate) create_recognizer:
        unsafe extern "C-unwind" fn(*const RecognizerConfig) -> *const NativeRecognizer,
    pub(crate) destroy_recognizer: unsafe extern "C-unwind" fn(*const NativeRecognizer),
    pub(crate) create_stream:
        unsafe extern "C-unwind" fn(*const NativeRecognizer) -> *const NativeStream,
    pub(crate) destroy_stream: unsafe extern "C-unwind" fn(*const NativeStream),
    pub(crate) accept_waveform:
        unsafe extern "C-unwind" fn(*const NativeStream, i32, *const f32, i32),
    pub(crate) decode_stream:
        unsafe extern "C-unwind" fn(*const NativeRecognizer, *const NativeStream),
    pub(crate) stream_result:
        unsafe extern "C-unwind" fn(*const NativeStream) -> *const RecognitionResultHead,
    pub(crate) destroy_result: unsafe extern "C-unwind" fn(*const RecognitionResultHead),
    pub(crate) create_synthesizer:
        unsafe extern "C-unwind" fn(*const SynthesizerConfig) -> *const NativeSynthesizer,
    pub(crate) destroy_synthesizer: unsafe extern "C-unwind" fn(*const NativeSynthesizer),
    pub(crate) speaker_count: unsafe extern "C-unwind" fn(*const NativeSynthesizer) -> i32,
    pub(crate) generate: unsafe extern "C-unwind" fn(
        *const NativeSynthesizer,
        *const c_char,
        *const GenerationConfig,
        ProgressCallback,
        *mut c_void,
    ) -> *const GeneratedAudio,
    pub(crate) destroy_audio: unsafe extern "C-unwind" fn(*const GeneratedAudio),
}

#[derive(Debug)]
pub(crate) struct MissingSymbol {
    pub(crate) symbol: String,
    pub(crate) reason: String,
}

impl Api {
    pub(crate) fn resolve(library: &ResidentLibrary) -> Result<Self, MissingSymbol> {
        unsafe {
            Ok(Self {
                create_recognizer: function(library, c"SherpaOnnxCreateOfflineRecognizer")?,
                destroy_recognizer: function(library, c"SherpaOnnxDestroyOfflineRecognizer")?,
                create_stream: function(library, c"SherpaOnnxCreateOfflineStream")?,
                destroy_stream: function(library, c"SherpaOnnxDestroyOfflineStream")?,
                accept_waveform: function(library, c"SherpaOnnxAcceptWaveformOffline")?,
                decode_stream: function(library, c"SherpaOnnxDecodeOfflineStream")?,
                stream_result: function(library, c"SherpaOnnxGetOfflineStreamResult")?,
                destroy_result: function(library, c"SherpaOnnxDestroyOfflineRecognizerResult")?,
                create_synthesizer: function(library, c"SherpaOnnxCreateOfflineTts")?,
                destroy_synthesizer: function(library, c"SherpaOnnxDestroyOfflineTts")?,
                speaker_count: function(library, c"SherpaOnnxOfflineTtsNumSpeakers")?,
                generate: function(library, c"SherpaOnnxOfflineTtsGenerateWithConfig")?,
                destroy_audio: function(library, c"SherpaOnnxDestroyOfflineTtsGeneratedAudio")?,
            })
        }
    }
}

pub(crate) fn version_function(
    library: &ResidentLibrary,
) -> Result<VersionFunction, MissingSymbol> {
    unsafe { function(library, c"SherpaOnnxGetVersionStr") }
}

unsafe fn function<F: Copy>(library: &ResidentLibrary, name: &CStr) -> Result<F, MissingSymbol> {
    const { assert!(size_of::<F>() == size_of::<NonNull<c_void>>()) };
    let address = library.symbol(name).map_err(|reason| MissingSymbol {
        symbol: name.to_string_lossy().into_owned(),
        reason,
    })?;
    Ok(unsafe { mem::transmute_copy::<NonNull<c_void>, F>(&address) })
}

#[cfg(all(test, target_pointer_width = "64"))]
mod tests {
    use std::mem::offset_of;

    use super::*;

    #[test]
    fn recognizer_config_matches_the_2_0_1_header() {
        assert_eq!(size_of::<RecognizerModelConfig>(), 504);
        assert_eq!(offset_of!(RecognizerModelConfig, tokens), 96);
        assert_eq!(offset_of!(RecognizerModelConfig, num_threads), 104);
        assert_eq!(offset_of!(RecognizerModelConfig, provider), 112);
        assert_eq!(offset_of!(RecognizerModelConfig, model_type), 120);
        assert_eq!(offset_of!(RecognizerModelConfig, sense_voice), 152);
        assert_eq!(offset_of!(RecognizerModelConfig, canary), 248);
        assert_eq!(offset_of!(RecognizerModelConfig, funasr_nano), 312);
        assert_eq!(offset_of!(RecognizerModelConfig, qwen3_asr), 408);
        assert_eq!(offset_of!(RecognizerModelConfig, cohere_transcribe), 472);

        assert_eq!(size_of::<RecognizerConfig>(), 624);
        assert_eq!(offset_of!(RecognizerConfig, model), 8);
        assert_eq!(offset_of!(RecognizerConfig, language_model), 512);
        assert_eq!(offset_of!(RecognizerConfig, decoding_method), 528);
        assert_eq!(offset_of!(RecognizerConfig, blank_penalty), 576);
        assert_eq!(offset_of!(RecognizerConfig, ctc_fst_decoder), 608);
    }

    #[test]
    fn synthesizer_config_matches_the_2_0_1_header() {
        assert_eq!(size_of::<SynthesizerModelConfig>(), 424);
        assert_eq!(offset_of!(SynthesizerModelConfig, num_threads), 56);
        assert_eq!(offset_of!(SynthesizerModelConfig, provider), 64);
        assert_eq!(offset_of!(SynthesizerModelConfig, kokoro), 128);
        assert_eq!(offset_of!(KokoroConfig, lexicon), 48);
        assert_eq!(offset_of!(SynthesizerModelConfig, pocket), 304);
        assert_eq!(offset_of!(SynthesizerModelConfig, supertonic), 368);

        assert_eq!(size_of::<SynthesizerConfig>(), 456);
        assert_eq!(offset_of!(SynthesizerConfig, rule_fars), 440);
    }

    #[test]
    fn call_records_match_the_2_0_1_header() {
        assert_eq!(size_of::<GenerationConfig>(), 104);
        assert_eq!(offset_of!(GenerationConfig, speaker), 8);
        assert_eq!(offset_of!(GenerationConfig, reference_audio), 16);
        assert_eq!(offset_of!(GenerationConfig, phoneme_codepoints), 56);
        assert_eq!(offset_of!(GenerationConfig, tokens), 80);
        assert_eq!(size_of::<GeneratedAudio>(), 16);
        assert_eq!(offset_of!(GeneratedAudio, sample_rate), 12);
        assert_eq!(offset_of!(RecognitionResultHead, language), 48);
    }
}
