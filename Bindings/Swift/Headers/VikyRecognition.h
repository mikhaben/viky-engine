#ifndef VIKY_RECOGNITION_H
#define VIKY_RECOGNITION_H

#include "VikyBridge.h"

#define VE_STT_TAKE_BATCH 1u
#define VE_STT_TAKE_STREAMING 2u
#define VE_STT_TAKE_CLOUD 3u
#define VE_STT_TAKE_REALTIME 4u

#define VE_STT_ENGINE_PARAKEET 1u
#define VE_STT_ENGINE_WHISPER_KIT 2u
#define VE_STT_ENGINE_COHERE 3u
#define VE_STT_ENGINE_OPENAI_COMPATIBLE 4u
#define VE_STT_ENGINE_ELEVEN_LABS 5u
#define VE_STT_ENGINE_XAI 6u
#define VE_STT_ENGINE_OPENAI_REALTIME 7u
#define VE_STT_ENGINE_COHERE_NANO 8u

#define VE_STT_JOIN_SINGLE_SPACE 1u
#define VE_STT_JOIN_SCRIPT_AWARE 2u

#define VE_STT_VOCABULARY_PROMPT 1u
#define VE_STT_VOCABULARY_REPEATED_FIELD 2u
#define VE_STT_VOCABULARY_UNSUPPORTED 3u

#define VE_STT_FORMAT_WAV 1u
#define VE_STT_FORMAT_AAC 2u
#define VE_STT_FORMAT_PCM16 3u

#define VE_STT_CREDENTIAL_NONE 0u
#define VE_STT_CREDENTIAL_BEARER 1u
#define VE_STT_CREDENTIAL_XI_API_KEY 2u

#define VE_STT_EVIDENCE_UNAVAILABLE 0u
#define VE_STT_EVIDENCE_NO_SPEECH 1u
#define VE_STT_EVIDENCE_SPEECH 2u

#define VE_STT_INPUT_AUDIO 1u
#define VE_STT_INPUT_AUDIO_ENDED 2u
#define VE_STT_INPUT_DECODED 3u
#define VE_STT_INPUT_DECODE_FAILED 4u
#define VE_STT_INPUT_DECODE_CANCELLED 5u
#define VE_STT_INPUT_ENCODED 6u
#define VE_STT_INPUT_ENCODE_FAILED 7u
#define VE_STT_INPUT_ACCEPTED 8u
#define VE_STT_INPUT_REFUSED 9u
#define VE_STT_INPUT_ATTEMPT_CANCELLED 10u
#define VE_STT_INPUT_WAIT_ELAPSED 11u
#define VE_STT_INPUT_TEXT_FRAME 12u
#define VE_STT_INPUT_PCM16 13u
#define VE_STT_INPUT_TRANSPORT_FAILED 14u
#define VE_STT_INPUT_CANCEL 15u

#define VE_STT_EFFECT_DECODE 1u
#define VE_STT_EFFECT_ABORT_DECODE 2u
#define VE_STT_EFFECT_DISCARD_AUDIO 3u
#define VE_STT_EFFECT_UPDATE 4u
#define VE_STT_EFFECT_ENCODE 5u
#define VE_STT_EFFECT_SEND 6u
#define VE_STT_EFFECT_WAIT 7u
#define VE_STT_EFFECT_ABORT_ATTEMPT 8u
#define VE_STT_EFFECT_RELEASE_PAYLOAD 9u
#define VE_STT_EFFECT_OPEN 10u
#define VE_STT_EFFECT_SEND_TEXT 11u
#define VE_STT_EFFECT_START_AUDIO 12u
#define VE_STT_EFFECT_CLOSE 13u
#define VE_STT_EFFECT_FINISH 14u

#define VE_STT_COMPLETION_NONE 0u
#define VE_STT_COMPLETION_TRANSCRIBED 1u
#define VE_STT_COMPLETION_FAILED 2u
#define VE_STT_COMPLETION_CANCELLED 3u

typedef struct VeRecognitionHints {
    VeText language;
    VeText context;
    const VeText *terms;
    uint64_t term_count;
} VeRecognitionHints;

typedef struct VeRecognitionLanguages {
    const VeText *codes;
    uint64_t code_count;
    uint32_t has_codes;
    uint32_t reserved;
    VeText default_code;
} VeRecognitionLanguages;

typedef struct VeRecognitionDescriptor {
    VeText name;
    VeText language_field;
    VeText prompt_field;
    VeText vocabulary_field;
    uint64_t prompt_character_limit;
    uint64_t vocabulary_limit;
    uint64_t upload_byte_ceiling;
    double segment_seconds;
    uint32_t vocabulary;
    uint32_t has_prompt_character_limit;
    uint32_t has_vocabulary_limit;
    uint32_t has_upload_byte_ceiling;
    uint32_t requires_key;
    uint32_t reserved;
} VeRecognitionDescriptor;

typedef struct VeRecognitionConfig {
    uint32_t abi_revision;
    uint32_t take;
    uint32_t engine;
    uint32_t join;
    uint32_t compress;
    uint32_t credential_available;
    uint32_t detector_qualified;
    uint32_t reserved;
    double sample_rate;
    VeSamples samples;
    VeRecognitionHints hints;
    VeRecognitionLanguages languages;
    VeText base_url;
    VeText model;
    VeText detector;
    const VeRecognitionDescriptor *descriptor;
} VeRecognitionConfig;

typedef struct VeRecognitionWord {
    VeText text;
    double start;
    double end;
    uint32_t has_end;
    uint32_t has_confidence;
    float confidence;
    uint32_t reserved;
} VeRecognitionWord;

typedef struct VeRecognitionSpan {
    double start;
    double end;
} VeRecognitionSpan;

typedef struct VeRecognitionDecode {
    VeText text;
    VeText language;
    const VeRecognitionWord *words;
    uint64_t word_count;
    const VeRecognitionSpan *textless_spans;
    uint64_t textless_span_count;
    uint32_t has_words;
    uint32_t has_textless_spans;
    uint32_t has_confidence;
    float confidence;
} VeRecognitionDecode;

typedef struct VeRecognitionInput {
    uint32_t tag;
    uint32_t evidence;
    uint32_t part;
    uint32_t number;
    uint64_t operation;
    uint64_t count;
    double jitter;
    VeSamples samples;
    const VeRecognitionDecode *decode;
    const VeFailure *failure;
    VeText text;
    const uint8_t *bytes;
    uint64_t byte_count;
} VeRecognitionInput;

typedef struct VeRecognitionField {
    VeText name;
    VeText value;
} VeRecognitionField;

typedef struct VeRecognitionForm {
    VeText boundary;
    const VeRecognitionField *fields;
    uint64_t field_count;
    const uint8_t *audio;
    uint64_t audio_count;
    uint32_t format;
    uint32_t reserved;
} VeRecognitionForm;

typedef struct VeRecognitionEffect {
    uint32_t tag;
    uint32_t part;
    uint32_t number;
    uint32_t format;
    uint32_t credential;
    uint32_t completion;
    uint64_t operation;
    uint64_t sample_start;
    uint64_t sample_end;
    uint64_t trailing_silence;
    double seconds;
    double sample_rate;
    VeText language;
    VeText prompt;
    VeText text;
    const VeRecognitionField *fields;
    uint64_t field_count;
    const VeTranscript *transcript;
    const VeFailure *failure;
} VeRecognitionEffect;

typedef struct VeRecognitionBatch {
    const VeRecognitionEffect *effects;
    uint64_t count;
    void *storage;
} VeRecognitionBatch;

typedef struct VeRecognitionBytes {
    const uint8_t *data;
    uint64_t count;
    void *storage;
} VeRecognitionBytes;

VE_LAYOUT(VeRecognitionHints, 64, 8);
VE_LAYOUT(VeRecognitionLanguages, 48, 8);
VE_LAYOUT(VeRecognitionDescriptor, 152, 8);
VE_LAYOUT(VeRecognitionConfig, 248, 8);
VE_LAYOUT(VeRecognitionWord, 56, 8);
VE_LAYOUT(VeRecognitionSpan, 16, 8);
VE_LAYOUT(VeRecognitionDecode, 96, 8);
VE_LAYOUT(VeRecognitionInput, 112, 8);
VE_LAYOUT(VeRecognitionField, 48, 8);
VE_LAYOUT(VeRecognitionForm, 64, 8);
VE_LAYOUT(VeRecognitionEffect, 176, 8);
VE_LAYOUT(VeRecognitionBatch, 24, 8);
VE_LAYOUT(VeRecognitionBytes, 24, 8);

int32_t ve_stt_create(const VeRecognitionConfig *config, uint64_t *take, VeRecognitionBatch *batch);
int32_t ve_stt_step(uint64_t take, const VeRecognitionInput *input, VeRecognitionBatch *batch);
void ve_stt_release(VeRecognitionBatch *batch);
int32_t ve_stt_close(uint64_t take);
int32_t ve_stt_encode_audio(uint32_t format, VeSamples samples, double sample_rate, VeRecognitionBytes *encoded);
int32_t ve_stt_form_body(const VeRecognitionForm *form, VeRecognitionBytes *body);
void ve_stt_release_bytes(VeRecognitionBytes *bytes);

#endif
