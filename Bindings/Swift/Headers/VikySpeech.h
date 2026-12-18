#ifndef VIKY_SPEECH_H
#define VIKY_SPEECH_H

#include "VikyBridge.h"

#define VE_SPEECH_INPUT_SPEAK 1u
#define VE_SPEECH_INPUT_CANCEL 2u
#define VE_SPEECH_INPUT_CANCEL_ALL 3u
#define VE_SPEECH_INPUT_HOLD_FOR_CAPTURE 4u
#define VE_SPEECH_INPUT_RELEASE_CAPTURE_HOLD 5u
#define VE_SPEECH_INPUT_CONFIGURE 6u
#define VE_SPEECH_INPUT_CHUNK_READY 7u
#define VE_SPEECH_INPUT_SYNTHESIS_ENDED 8u
#define VE_SPEECH_INPUT_SYNTHESIS_CANCELLED 9u
#define VE_SPEECH_INPUT_SYNTHESIS_FAILED 10u
#define VE_SPEECH_INPUT_OUTPUT_OPENED 11u
#define VE_SPEECH_INPUT_OUTPUT_OPEN_FAILED 12u
#define VE_SPEECH_INPUT_CHUNK_ENQUEUED 13u
#define VE_SPEECH_INPUT_ENQUEUE_FAILED 14u
#define VE_SPEECH_INPUT_LEVEL_MEASURED 15u
#define VE_SPEECH_INPUT_PLAYBACK_FINISHED 16u
#define VE_SPEECH_INPUT_PLAYBACK_FAILED 17u
#define VE_SPEECH_INPUT_FLUSHED 18u
#define VE_SPEECH_INPUT_SHUTDOWN 19u
#define VE_SPEECH_INPUT_TERMINATE 20u
#define VE_SPEECH_INPUT_FIRST_FRAME_OBSERVED 21u

#define VE_SPEECH_MODE_INTERRUPT 1u
#define VE_SPEECH_MODE_ENQUEUE 2u

#define VE_SPEECH_EFFECT_EMIT 1u
#define VE_SPEECH_EFFECT_BEGIN_SYNTHESIS 2u
#define VE_SPEECH_EFFECT_PULL_CHUNK 3u
#define VE_SPEECH_EFFECT_CANCEL_SYNTHESIS 4u
#define VE_SPEECH_EFFECT_OPEN_OUTPUT 5u
#define VE_SPEECH_EFFECT_ENQUEUE_CHUNK 6u
#define VE_SPEECH_EFFECT_FINISH_OUTPUT 7u
#define VE_SPEECH_EFFECT_FLUSH_OUTPUT 8u
#define VE_SPEECH_EFFECT_STOP_OUTPUT 9u
#define VE_SPEECH_EFFECT_FINISH_EVENTS 10u

#define VE_SPEECH_EVENT_SPEAKING_CHANGED 1u
#define VE_SPEECH_EVENT_REFUSED 2u
#define VE_SPEECH_EVENT_SCHEDULED 3u
#define VE_SPEECH_EVENT_STARTED 4u
#define VE_SPEECH_EVENT_OUTPUT_OPENED 5u
#define VE_SPEECH_EVENT_FIRST_FRAME_RENDERED 6u
#define VE_SPEECH_EVENT_OUTPUT_LEVEL 7u
#define VE_SPEECH_EVENT_ENDED 8u
#define VE_SPEECH_EVENT_ENGINE_ERROR 9u

#define VE_SPEECH_END_NONE 0u
#define VE_SPEECH_END_FINISHED 1u
#define VE_SPEECH_END_CANCELLED 2u
#define VE_SPEECH_END_FAILED 3u

#define VE_SPEECH_PROVIDER_OPENAI 1u
#define VE_SPEECH_PROVIDER_OPENROUTER 2u
#define VE_SPEECH_PROVIDER_XAI 3u
#define VE_SPEECH_PROVIDER_ELEVENLABS 4u
#define VE_SPEECH_PROVIDER_GOOGLE 5u

#define VE_SPEECH_CREDENTIAL_NONE 0u
#define VE_SPEECH_CREDENTIAL_AUTHORIZATION_BEARER 1u
#define VE_SPEECH_CREDENTIAL_XI_API_KEY 2u
#define VE_SPEECH_CREDENTIAL_X_GOOG_API_KEY 3u

#define VE_SPEECH_AUDIO_NONE 0u
#define VE_SPEECH_AUDIO_RESPONSE_BODY 1u
#define VE_SPEECH_AUDIO_CONTAINER 2u
#define VE_SPEECH_AUDIO_SAMPLES 3u

typedef struct VeSpeechPolicy {
    int64_t queue_limit;
    double level_interval_seconds;
} VeSpeechPolicy;

typedef struct VeSpeechConfig {
    uint32_t abi_revision;
    uint32_t reserved;
    VeSpeechPolicy policy;
} VeSpeechConfig;

typedef struct VeSpeechInput {
    uint32_t tag;
    uint32_t mode;
    uint64_t at_nanoseconds;
    uint64_t run;
    uint64_t adapter;
    uint64_t frames;
    double sample_rate;
    double played_seconds;
    float rms;
    float peak;
    VeText request;
    VeText text;
    VeText voice;
    const VeFailure *failure;
    const VeSpeechPolicy *policy;
} VeSpeechInput;

typedef struct VeSpeechEvent {
    uint32_t tag;
    uint32_t is_speaking;
    uint64_t run;
    uint64_t ahead;
    double sample_rate;
    double played_seconds;
    double first_chunk_milliseconds;
    double synthesis_milliseconds;
    double playback_milliseconds;
    uint32_t has_first_chunk_milliseconds;
    uint32_t has_synthesis_milliseconds;
    uint32_t has_playback_milliseconds;
    uint32_t end_reason;
    float rms;
    float peak;
    VeText request;
    VeText voice;
    const VeFailure *failure;
} VeSpeechEvent;

typedef struct VeSpeechEffect {
    uint32_t tag;
    uint32_t stops_device;
    uint64_t run;
    uint64_t adapter;
    double sample_rate;
    VeText request;
    VeText text;
    VeText voice;
    const VeSpeechEvent *event;
} VeSpeechEffect;

typedef struct VeSpeechBatch {
    const VeSpeechEffect *effects;
    uint64_t count;
    void *storage;
} VeSpeechBatch;

typedef struct VeSpeechSelection {
    uint32_t provider;
    uint32_t has_api_key;
    VeText model;
    VeText voice;
    VeText style;
    VeText text;
    VeText requested_voice;
} VeSpeechSelection;

typedef struct VeSpeechCall {
    uint32_t credential;
    uint32_t reserved;
    double timeout_seconds;
    VeText url;
    VeText body;
    const VeFailure *failure;
    void *storage;
} VeSpeechCall;

typedef struct VeSpeechAudio {
    uint32_t kind;
    uint32_t reserved;
    double sample_rate;
    VeSamples samples;
    const uint8_t *bytes;
    uint64_t byte_count;
    VeText file_extension;
    const VeFailure *failure;
    void *storage;
} VeSpeechAudio;

VE_LAYOUT(VeSpeechPolicy, 16, 8);
VE_LAYOUT(VeSpeechConfig, 24, 8);
VE_LAYOUT(VeSpeechInput, 152, 8);
VE_LAYOUT(VeSpeechEvent, 144, 8);
VE_LAYOUT(VeSpeechEffect, 112, 8);
VE_LAYOUT(VeSpeechBatch, 24, 8);
VE_LAYOUT(VeSpeechSelection, 128, 8);
VE_LAYOUT(VeSpeechCall, 80, 8);
VE_LAYOUT(VeSpeechAudio, 88, 8);

int32_t ve_speech_create(const VeSpeechConfig *config, uint64_t *session, VeSpeechBatch *batch);
int32_t ve_speech_step(uint64_t session, const VeSpeechInput *input, VeSpeechBatch *batch);
void ve_speech_release(VeSpeechBatch *batch);
int32_t ve_speech_close(uint64_t session);

int32_t ve_speech_plan(const VeSpeechSelection *selection, VeSpeechCall *call);
void ve_speech_release_call(VeSpeechCall *call);
int32_t ve_speech_read_audio(uint32_t provider, const uint8_t *bytes, uint64_t count, VeSpeechAudio *audio);
void ve_speech_release_audio(VeSpeechAudio *audio);

#endif
