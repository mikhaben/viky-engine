#ifndef VIKY_MEETING_H
#define VIKY_MEETING_H

#include "VikyBridge.h"

#define VE_MEETING_SOURCE_MICROPHONE 1u
#define VE_MEETING_SOURCE_SYSTEM 2u

#define VE_MEETING_INPUT_START 1u
#define VE_MEETING_INPUT_REPLAY 2u
#define VE_MEETING_INPUT_STOP_ARCHIVING 3u
#define VE_MEETING_INPUT_STOP 4u
#define VE_MEETING_INPUT_CANCEL 5u
#define VE_MEETING_INPUT_RECOGNIZER_PREPARED 6u
#define VE_MEETING_INPUT_CAPTURE_STARTED 7u
#define VE_MEETING_INPUT_CAPTURED 8u
#define VE_MEETING_INPUT_CAPTURE_ENDED 9u
#define VE_MEETING_INPUT_CAPTURE_STOPPED 10u
#define VE_MEETING_INPUT_ARCHIVE_APPENDED 11u
#define VE_MEETING_INPUT_ARCHIVE_CLOSED 12u
#define VE_MEETING_INPUT_DIARIZER_OPENED 13u
#define VE_MEETING_INPUT_LABEL_PROBABILITIES 14u
#define VE_MEETING_INPUT_LABEL_EMBEDDING 15u
#define VE_MEETING_INPUT_LABEL_TEXT 16u
#define VE_MEETING_INPUT_LABEL_FAILED 17u
#define VE_MEETING_INPUT_RECOGNITION_CONSUMED 18u
#define VE_MEETING_INPUT_RECOGNIZED 19u
#define VE_MEETING_INPUT_RECOGNITION_ENDED 20u
#define VE_MEETING_INPUT_ARCHIVE_INSPECTED 21u
#define VE_MEETING_INPUT_ARCHIVE_READ 22u
#define VE_MEETING_INPUT_TIMER_FIRED 23u

#define VE_MEETING_EFFECT_STATE_CHANGED 1u
#define VE_MEETING_EFFECT_SOURCE_STATE 2u
#define VE_MEETING_EFFECT_SOURCE_LEVEL 3u
#define VE_MEETING_EFFECT_TRANSCRIPT_PREVIEW 4u
#define VE_MEETING_EFFECT_TRANSCRIPT_SEGMENT 5u
#define VE_MEETING_EFFECT_WINDOW_LABELLED 6u
#define VE_MEETING_EFFECT_SPEAKER_REMAPPED 7u
#define VE_MEETING_EFFECT_LABELLING_STOPPED 8u
#define VE_MEETING_EFFECT_SOURCE_FAILED 9u
#define VE_MEETING_EFFECT_FINISHED 10u
#define VE_MEETING_EFFECT_RETURNED 11u
#define VE_MEETING_EFFECT_SETTLED 12u
#define VE_MEETING_EFFECT_PREPARE_RECOGNIZER 13u
#define VE_MEETING_EFFECT_OPEN_ARCHIVE 14u
#define VE_MEETING_EFFECT_APPEND_ARCHIVE 15u
#define VE_MEETING_EFFECT_CLOSE_ARCHIVE 16u
#define VE_MEETING_EFFECT_OPEN_DIARIZER 17u
#define VE_MEETING_EFFECT_DIARIZE 18u
#define VE_MEETING_EFFECT_FINISH_DIARIZER 19u
#define VE_MEETING_EFFECT_EMBED 20u
#define VE_MEETING_EFFECT_DECODE_TURN 21u
#define VE_MEETING_EFFECT_START_SYSTEM_CAPTURE 22u
#define VE_MEETING_EFFECT_START_MICROPHONE_CAPTURE 23u
#define VE_MEETING_EFFECT_STOP_CAPTURE 24u
#define VE_MEETING_EFFECT_OPEN_RECOGNITION 25u
#define VE_MEETING_EFFECT_FEED_RECOGNITION 26u
#define VE_MEETING_EFFECT_FINISH_RECOGNITION 27u
#define VE_MEETING_EFFECT_DECODE_WINDOW 28u
#define VE_MEETING_EFFECT_INSPECT_ARCHIVE 29u
#define VE_MEETING_EFFECT_READ_ARCHIVE 30u
#define VE_MEETING_EFFECT_START_TIMER 31u
#define VE_MEETING_EFFECT_CANCEL_TIMER 32u
#define VE_MEETING_EFFECT_CANCEL_RECOGNITION 33u
#define VE_MEETING_EFFECT_CANCEL_LABELLING 34u
#define VE_MEETING_EFFECT_CANCEL_ARCHIVE_READ 35u
#define VE_MEETING_EFFECT_CANCEL_TAKE 36u
#define VE_MEETING_EFFECT_PASS_PROGRESS 37u
#define VE_MEETING_EFFECT_PASS_FINISHED 38u

#define VE_MEETING_CALL_START 1u
#define VE_MEETING_CALL_REPLAY 2u

#define VE_MEETING_STATE_IDLE 1u
#define VE_MEETING_STATE_PREPARING 2u
#define VE_MEETING_STATE_RECORDING 3u
#define VE_MEETING_STATE_STOPPING 4u
#define VE_MEETING_STATE_TRANSCRIBING 5u
#define VE_MEETING_STATE_COMPLETED 6u
#define VE_MEETING_STATE_PARTIAL 7u
#define VE_MEETING_STATE_FAILED 8u
#define VE_MEETING_STATE_CANCELLED 9u

#define VE_MEETING_SOURCE_STATE_WAITING_FOR_SIGNAL 1u
#define VE_MEETING_SOURCE_STATE_ACTIVE 2u
#define VE_MEETING_SOURCE_STATE_FAILED 3u

#define VE_MEETING_OUTCOME_UNREPORTED 0u
#define VE_MEETING_OUTCOME_OFF 1u
#define VE_MEETING_OUTCOME_CAPTURED 2u
#define VE_MEETING_OUTCOME_EMPTY 3u
#define VE_MEETING_OUTCOME_TRUNCATED 4u

#define VE_MEETING_FACT_UNREPORTED 0u
#define VE_MEETING_FACT_NO 1u
#define VE_MEETING_FACT_YES 2u

#define VE_MEETING_TRANSCRIPT_ADD 1u
#define VE_MEETING_TRANSCRIPT_RENAME 2u

#define VE_MEETING_PASS_LABEL 1u
#define VE_MEETING_PASS_REPAIR_SEAMS 2u

typedef struct VeMeetingConfig {
    uint32_t abi_revision;
    uint32_t system_streaming;
    uint32_t has_microphone;
    uint32_t microphone_streaming;
    uint32_t labels_speakers;
    uint32_t has_finalization_deadline;
    double system_window_seconds;
    double microphone_window_seconds;
    double finalization_deadline_seconds;
} VeMeetingConfig;

typedef struct VeMeetingSegment {
    uint8_t id[16];
    uint32_t source;
    uint32_t reserved;
    double start_seconds;
    double end_seconds;
    VeText text;
    VeText speaker;
} VeMeetingSegment;

typedef struct VeMeetingWindow {
    uint32_t source;
    uint32_t reserved;
    uint64_t index;
    double start_seconds;
    double end_seconds;
    const VeMeetingSegment *segments;
    uint64_t segment_count;
} VeMeetingWindow;

typedef struct VeMeetingSpeaker {
    VeText id;
    VeText name;
    VeSamples embedding;
} VeMeetingSpeaker;

typedef struct VeMeetingStart {
    uint32_t archives_audio;
    uint32_t has_device;
    VeText device_uid;
    VeText device_model;
    const VeMeetingSpeaker *speakers;
    uint64_t speaker_count;
} VeMeetingStart;

typedef struct VeMeetingDiarizer {
    uint64_t slot_count;
    double frame_seconds;
    uint32_t embeds_voices;
    uint32_t reserved;
} VeMeetingDiarizer;

typedef struct VeMeetingArchiveLane {
    uint32_t source;
    uint32_t has_frame_count;
    uint64_t frame_count;
    const VeFailure *failure;
} VeMeetingArchiveLane;

typedef struct VeMeetingInput {
    uint32_t tag;
    uint32_t source;
    uint32_t text_state;
    uint32_t sources;
    uint64_t epoch;
    double now_seconds;
    uint64_t window;
    uint64_t operation;
    uint64_t sample;
    double start_seconds;
    double end_seconds;
    uint8_t id_seed[16];
    VeSamples samples;
    VeText text;
    const VeFailure *failure;
    const VeMeetingStart *start;
    const VeMeetingDiarizer *diarizer;
    const VeMeetingArchiveLane *archive_lanes;
    uint64_t archive_lane_count;
} VeMeetingInput;

typedef struct VeMeetingLane {
    uint32_t source;
    uint32_t outcome;
    uint32_t archive_has_frames;
    uint32_t labelling_complete;
    const VeFailure *failure;
} VeMeetingLane;

typedef struct VeMeetingResult {
    uint32_t state;
    uint32_t reserved;
    double duration_seconds;
    const VeMeetingSegment *segments;
    uint64_t segment_count;
    const VeMeetingWindow *windows;
    uint64_t window_count;
    const VeMeetingLane *lanes;
    uint64_t lane_count;
    const VeMeetingSpeaker *speakers;
    uint64_t speaker_count;
} VeMeetingResult;

typedef struct VeMeetingEffect {
    uint32_t tag;
    uint32_t source;
    uint64_t epoch;
    uint64_t window;
    uint64_t operation;
    uint64_t sample;
    uint64_t sample_count;
    double seconds;
    uint32_t state;
    uint32_t call;
    float level_dbfs;
    uint32_t reserved;
    VeSamples samples;
    VeText text;
    VeText detail;
    VeText name;
    const VeFailure *failure;
    const VeMeetingSegment *segment;
    const VeMeetingWindow *labelled_window;
    const VeMeetingResult *result;
} VeMeetingEffect;

typedef struct VeMeetingBatch {
    const VeMeetingEffect *effects;
    uint64_t effect_count;
    const VeMeetingSegment *segments;
    uint64_t segment_count;
    void *storage;
} VeMeetingBatch;

typedef struct VeMeetingTranscriptInput {
    uint32_t tag;
    uint32_t reserved;
    const VeMeetingSegment *segments;
    uint64_t segment_count;
    const VeMeetingWindow *windows;
    uint64_t window_count;
    VeText from;
    VeText to;
} VeMeetingTranscriptInput;

typedef struct VeMeetingPass {
    uint32_t abi_revision;
    uint32_t tag;
    uint8_t id_seed[16];
    double block_seconds;
    double max_turn_seconds;
    double grid_seconds;
    const VeMeetingArchiveLane *archive_lanes;
    uint64_t archive_lane_count;
    const VeMeetingSpeaker *speakers;
    uint64_t speaker_count;
    const VeMeetingSegment *segments;
    uint64_t segment_count;
} VeMeetingPass;

VE_LAYOUT(VeMeetingConfig, 48, 8);
VE_LAYOUT(VeMeetingSegment, 88, 8);
VE_LAYOUT(VeMeetingWindow, 48, 8);
VE_LAYOUT(VeMeetingSpeaker, 64, 8);
VE_LAYOUT(VeMeetingStart, 72, 8);
VE_LAYOUT(VeMeetingDiarizer, 24, 8);
VE_LAYOUT(VeMeetingArchiveLane, 24, 8);
VE_LAYOUT(VeMeetingInput, 168, 8);
VE_LAYOUT(VeMeetingLane, 24, 8);
VE_LAYOUT(VeMeetingResult, 80, 8);
VE_LAYOUT(VeMeetingEffect, 192, 8);
VE_LAYOUT(VeMeetingBatch, 40, 8);
VE_LAYOUT(VeMeetingTranscriptInput, 88, 8);
VE_LAYOUT(VeMeetingPass, 96, 8);

double ve_meeting_grid_seconds(void);
int32_t ve_meeting_create(const VeMeetingConfig *config, uint64_t *meeting, VeMeetingBatch *batch);
int32_t ve_meeting_step(uint64_t meeting, const VeMeetingInput *input, VeMeetingBatch *batch);
int32_t ve_meeting_close(uint64_t meeting);
int32_t ve_meeting_transcript_create(uint32_t abi_revision, double grid_seconds, uint64_t *transcript);
int32_t ve_meeting_transcript_apply(
    uint64_t transcript, const VeMeetingTranscriptInput *input, VeMeetingBatch *batch);
int32_t ve_meeting_transcript_close(uint64_t transcript);
int32_t ve_meeting_pass_create(const VeMeetingPass *request, uint64_t *pass, VeMeetingBatch *batch);
int32_t ve_meeting_pass_step(uint64_t pass, const VeMeetingInput *input, VeMeetingBatch *batch);
int32_t ve_meeting_pass_close(uint64_t pass);
void ve_meeting_release(VeMeetingBatch *batch);

#endif
