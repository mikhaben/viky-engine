#ifndef VIKY_BRIDGE_H
#define VIKY_BRIDGE_H

#include <stdbool.h>
#include <stdint.h>

#define VE_ABI_REVISION 2u

#define VE_STATUS_OK 0
#define VE_STATUS_INVALID_INPUT 1
#define VE_STATUS_STALE_HANDLE 2
#define VE_STATUS_INCOMPATIBLE_ABI 3
#define VE_STATUS_POLICY_REJECTED 4
#define VE_STATUS_CLOSED 5
#define VE_STATUS_POISONED 6

#define VE_CAPABILITY_AUDIO_INPUT 1u
#define VE_CAPABILITY_STT_BATCH 2u
#define VE_CAPABILITY_STT_STREAMING 4u
#define VE_CAPABILITY_TTS 8u
#define VE_CAPABILITY_AUDIO_OUTPUT 16u

#define VE_INPUT_CONFIGURE 1u
#define VE_INPUT_START_TURN 2u
#define VE_INPUT_STOP_TURN 3u
#define VE_INPUT_CANCEL_TURN 4u
#define VE_INPUT_SPEAK 5u
#define VE_INPUT_SELECT_INPUT_DEVICE 6u
#define VE_INPUT_PUSH_AUDIO 7u
#define VE_INPUT_SHUTDOWN 8u
#define VE_INPUT_PUSH_REJECTED 9u
#define VE_INPUT_CAPTURE_FAILED 10u
#define VE_INPUT_CAPTURE_ENDED 11u
#define VE_INPUT_AUDIO 12u
#define VE_INPUT_STT_RESULT 13u
#define VE_INPUT_STT_ENDED 14u
#define VE_INPUT_STT_CANCELLED 15u
#define VE_INPUT_STT_FAILED 16u
#define VE_INPUT_TIMER_FIRED 17u
#define VE_INPUT_DEVICE 18u
#define VE_INPUT_SPEECH_FAILED 19u

#define VE_EFFECT_EMIT 1u
#define VE_EFFECT_RESET_TAKE 2u
#define VE_EFFECT_ADMIT_AUDIO 3u
#define VE_EFFECT_RETAIN_TAKE 4u
#define VE_EFFECT_DISCARD_TAKE 5u
#define VE_EFFECT_START_CAPTURE 6u
#define VE_EFFECT_STOP_CAPTURE 7u
#define VE_EFFECT_BEGIN_BATCH_STT 8u
#define VE_EFFECT_BEGIN_STREAMING_STT 9u
#define VE_EFFECT_FINALIZE_STT 10u
#define VE_EFFECT_CANCEL_STT 11u
#define VE_EFFECT_START_TIMER 12u
#define VE_EFFECT_CANCEL_TIMER 13u
#define VE_EFFECT_USE_AUDIO_INPUT 14u
#define VE_EFFECT_RELEASE_MODULES 15u
#define VE_EFFECT_FINISH_EVENTS 16u
#define VE_EFFECT_USE_SPEECH 17u

#define VE_ADMIT_TO_TAKE 1u
#define VE_ADMIT_TO_STT 2u

#define VE_EVENT_SESSION_STATE 1u
#define VE_EVENT_AUDIO_LEVEL 2u
#define VE_EVENT_INPUT_DEVICE 3u
#define VE_EVENT_TURN_STARTED 4u
#define VE_EVENT_STT_PARTIAL 5u
#define VE_EVENT_TURN_COMPLETED 6u
#define VE_EVENT_TURN_FAILED 7u
#define VE_EVENT_TURN_CANCELLED 8u
#define VE_EVENT_TURN_PROGRESS 9u
#define VE_EVENT_CAPABILITY_MISSING 10u
#define VE_EVENT_ENGINE_ERROR 11u

#define VE_STATE_IDLE 1u
#define VE_STATE_CAPTURING 2u
#define VE_STATE_TRANSCRIBING 3u
#define VE_STATE_ERROR 4u

#define VE_ORIGIN_HUMAN 1u
#define VE_ORIGIN_API 2u

#define VE_CANCEL_USER 1u
#define VE_CANCEL_SUPERSEDED 2u
#define VE_CANCEL_POLICY 3u

#define VE_VERDICT_NONE 0u
#define VE_VERDICT_TOO_SHORT 1u
#define VE_VERDICT_TOO_QUIET 2u

#define VE_STAGE_CAPTURE 1u
#define VE_STAGE_STT 2u

#define VE_TRANSCRIPT_PREVIEW 1u
#define VE_TRANSCRIPT_LOCKED 2u
#define VE_TRANSCRIPT_FINAL 3u

#define VE_MODULE_AUDIO_INPUT 1u
#define VE_MODULE_AUDIO_OUTPUT 2u
#define VE_MODULE_STT 3u
#define VE_MODULE_TTS 4u
#define VE_MODULE_AEC 5u
#define VE_MODULE_SESSION 6u

#define VE_FAILURE_FATAL 1u
#define VE_FAILURE_RECOVERABLE 2u

#define VE_RETRYABLE_UNCLASSIFIED 0u
#define VE_RETRYABLE_NO 1u
#define VE_RETRYABLE_YES 2u

#define VE_DEVICE_LOST 1u
#define VE_DEVICES_CHANGED 2u
#define VE_DEVICE_UNKNOWN 3u

typedef struct VeText {
    const uint8_t *data;
    uint64_t count;
    uint32_t present;
    uint32_t reserved;
} VeText;

typedef struct VeSamples {
    const float *data;
    uint64_t count;
} VeSamples;

typedef struct VeFailure {
    uint32_t module;
    uint32_t kind;
    VeText code;
    VeText message;
    VeText underlying;
    double retry_after_seconds;
    uint32_t has_retry_after;
    uint32_t retryable;
} VeFailure;

typedef struct VeWord {
    VeText word;
    double start;
    double end;
} VeWord;

typedef struct VeSegment {
    int64_t index;
    double start;
    double end;
    VeText text;
    const VeFailure *failure;
    uint32_t skipped_silent;
    uint32_t reserved;
} VeSegment;

typedef struct VeTranscript {
    VeText text;
    VeText language;
    const VeWord *words;
    uint64_t word_count;
    const VeSegment *segments;
    uint64_t segment_count;
    uint32_t state;
    uint32_t has_words;
    uint32_t has_segments;
    uint32_t has_confidence;
    float confidence;
    uint32_t reserved;
} VeTranscript;

typedef struct VeDeviceEvent {
    uint32_t kind;
    uint32_t reserved;
    VeText id;
    VeText name;
    VeText model_id;
    VeText unknown_type;
} VeDeviceEvent;

typedef struct VePolicy {
    double min_take_seconds;
    double max_take_seconds;
    double stt_timeout_seconds;
    double stt_timeout_audio_span_seconds;
    double level_event_interval;
    double stall_report_seconds;
    int64_t speech_queue_limit;
    float silence_floor_dbfs;
    uint32_t sanitize_spoken_text;
    uint32_t retain_take_audio;
    uint32_t reserved;
} VePolicy;

typedef struct VeConfig {
    uint32_t abi_revision;
    uint32_t capabilities;
    VePolicy policy;
} VeConfig;

typedef struct VeInput {
    uint32_t tag;
    uint32_t origin;
    uint32_t transcribe;
    uint32_t reason;
    uint64_t at_nanoseconds;
    uint64_t operation;
    VeSamples samples;
    const VePolicy *policy;
    const VeFailure *failure;
    const VeTranscript *transcript;
    const VeDeviceEvent *device_event;
} VeInput;

typedef struct VeEvent {
    uint32_t tag;
    uint32_t state;
    uint32_t origin;
    uint32_t reason;
    uint64_t turn;
    uint32_t stage;
    uint32_t module;
    uint32_t transcript_state;
    uint32_t verdict;
    double verdict_measured;
    double verdict_limit;
    double elapsed_seconds;
    double capture_milliseconds;
    double stt_milliseconds;
    uint32_t has_capture_milliseconds;
    uint32_t has_stt_milliseconds;
    float rms;
    float peak;
    VeText text;
    VeText language;
    VeText command;
    const VeFailure *failure;
    const VeTranscript *transcript;
    const VeDeviceEvent *device_event;
} VeEvent;

typedef struct VeEffect {
    uint32_t tag;
    uint32_t admission;
    uint64_t operation;
    uint64_t turn;
    double seconds;
    const VeEvent *event;
} VeEffect;

typedef struct VeBatch {
    const VeEffect *effects;
    uint64_t count;
    void *storage;
} VeBatch;

#define VE_LAYOUT(type, size, alignment)                                        \
    _Static_assert(sizeof(type) == (size), #type " size differs from Rust");    \
    _Static_assert(_Alignof(type) == (alignment), #type " alignment differs from Rust")

VE_LAYOUT(VeText, 24, 8);
VE_LAYOUT(VeSamples, 16, 8);
VE_LAYOUT(VeFailure, 96, 8);
VE_LAYOUT(VeWord, 40, 8);
VE_LAYOUT(VeSegment, 64, 8);
VE_LAYOUT(VeTranscript, 104, 8);
VE_LAYOUT(VeDeviceEvent, 104, 8);
VE_LAYOUT(VePolicy, 72, 8);
VE_LAYOUT(VeConfig, 80, 8);
VE_LAYOUT(VeInput, 80, 8);
VE_LAYOUT(VeEvent, 192, 8);
VE_LAYOUT(VeEffect, 40, 8);
VE_LAYOUT(VeBatch, 24, 8);

uint32_t ve_abi(void);
int32_t ve_create(const VeConfig *config, uint64_t *session, VeBatch *batch);
int32_t ve_step(uint64_t session, const VeInput *input, VeBatch *batch);
void ve_release(VeBatch *batch);
int32_t ve_close(uint64_t session);

#include "VikyAudio.h"
#include "VikyRecognition.h"
#include "VikySpeech.h"
#include "VikyMeeting.h"
#include "VikyModels.h"

typedef struct VeTinyASRRequest {
    VeSamples samples;
    VeText language;
    VeText context;
    const VeText *candidates;
    uint64_t candidate_count;
    const VeText *terms;
    uint64_t term_count;
} VeTinyASRRequest;

typedef void (*VeTinyASRReply)(void *context, const VeTranscript *transcript, const VeFailure *failure);
typedef bool (*VeTinyASRCancelled)(void);

int32_t ve_tinyasr_open(VeText path, uint64_t *model, void *context, VeTinyASRReply reply);
int32_t ve_tinyasr_decode(uint64_t model, const VeTinyASRRequest *request, void *context,
                          VeTinyASRReply reply, VeTinyASRCancelled cancelled);
void ve_tinyasr_close(uint64_t model);

#endif
