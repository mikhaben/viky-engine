#ifndef VIKY_AUDIO_H
#define VIKY_AUDIO_H

#include "VikyBridge.h"

#define VE_AUDIO_STATUS_REFUSED 16
#define VE_AUDIO_STATUS_LEASED 17

#define VE_AUDIO_REFUSAL_NONE 0u
#define VE_AUDIO_REFUSAL_OTHER 1u
#define VE_AUDIO_REFUSAL_STALE_LEASE 2u
#define VE_AUDIO_REFUSAL_WRONG_DEVICE 3u
#define VE_AUDIO_REFUSAL_STALE_GRAPH 4u

#define VE_AUDIO_EVENT_LEVEL 1u
#define VE_AUDIO_EVENT_STARTED 2u
#define VE_AUDIO_EVENT_AUDIO 3u
#define VE_AUDIO_EVENT_ENDED 4u

#define VE_AUDIO_END_SILENCE 1u
#define VE_AUDIO_END_STOPPED 2u
#define VE_AUDIO_END_DISARMED 3u

typedef struct VeAudioPacket {
    VeText device;
    VeSamples samples;
    uint64_t graph_epoch;
    int64_t start_sample;
    uint64_t captured_at_nanoseconds;
    uint32_t has_capture_time;
    uint32_t reserved;
} VeAudioPacket;

typedef struct VeAudioSegment {
    uint64_t offset;
    uint64_t count;
    int64_t start_sample;
    uint64_t lost_samples;
} VeAudioSegment;

typedef struct VeAudioEvent {
    uint32_t tag;
    uint32_t end_cause;
    int64_t at_sample;
    VeSamples samples;
    int64_t samples_start;
    float dbfs;
    uint32_t reserved;
} VeAudioEvent;

typedef struct VeAudioActivation {
    float speech_threshold_dbfs;
    uint32_t window_samples;
    uint64_t attack_samples;
    uint64_t hangover_samples;
    uint64_t pre_roll_samples;
} VeAudioActivation;

typedef struct VeAudioReply {
    const VeAudioSegment *segments;
    uint64_t segment_count;
    const VeAudioEvent *events;
    uint64_t event_count;
    VeText refusal_code;
    VeText refusal_message;
    uint32_t refusal;
    uint32_t reserved;
    void *storage;
} VeAudioReply;

VE_LAYOUT(VeAudioPacket, 72, 8);
VE_LAYOUT(VeAudioSegment, 32, 8);
VE_LAYOUT(VeAudioEvent, 48, 8);
VE_LAYOUT(VeAudioActivation, 32, 8);
VE_LAYOUT(VeAudioReply, 96, 8);

int32_t ve_arbiter_create(uint64_t *arbiter);
int32_t ve_arbiter_close(uint64_t arbiter);

int32_t ve_audio_acquire(uint64_t arbiter, VeText device, uint64_t owner, uint64_t *lease, VeAudioReply *reply);
int32_t ve_audio_rebind(
    uint64_t arbiter, uint64_t lease, uint64_t activator, VeText device, uint64_t *rebound, VeAudioReply *reply);
int32_t ve_audio_pause(
    uint64_t arbiter, uint64_t lease, uint64_t at_nanoseconds, uint32_t paused, VeAudioReply *reply);
int32_t ve_audio_admit(
    uint64_t arbiter, uint64_t lease, uint64_t activator, const VeAudioPacket *packet, VeAudioReply *reply);
int32_t ve_audio_revoke(uint64_t arbiter, uint64_t lease);
int32_t ve_audio_release(uint64_t arbiter, uint64_t lease);
void ve_audio_reply_release(VeAudioReply *reply);

int32_t ve_audio_budget_create(uint64_t parent, uint64_t limit_samples, uint64_t *budget);
int32_t ve_audio_budget_used(uint64_t budget, uint64_t *samples);
int32_t ve_audio_budget_close(uint64_t budget);
int32_t ve_audio_reserve(uint64_t budget, uint64_t samples, uint64_t *reservation, VeAudioReply *reply);
int32_t ve_audio_unreserve(uint64_t reservation);

int32_t ve_audio_activator_create(
    uint64_t budget, const VeAudioActivation *policy, uint64_t *activator, VeAudioReply *reply);
int32_t ve_audio_activator_arm(
    uint64_t activator, uint64_t lease, uint64_t at_nanoseconds, VeAudioReply *reply);
int32_t ve_audio_activator_end(uint64_t activator, uint32_t cause, VeAudioReply *reply);
int32_t ve_audio_activator_drained(uint64_t activator);
int32_t ve_audio_activator_clear_pre_roll(uint64_t activator);
int32_t ve_audio_activator_close(uint64_t activator);

#endif
