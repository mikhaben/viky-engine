#ifndef VIKY_MODELS_H
#define VIKY_MODELS_H

#include "VikyBridge.h"

#define VE_MODELS_STATUS_BUSY 64

#define VE_MODELS_OPERATION_LEASE 1u
#define VE_MODELS_OPERATION_INSTALL 2u
#define VE_MODELS_OPERATION_REMOVE 3u
#define VE_MODELS_OPERATION_UNLOAD 4u

#define VE_MODELS_OUTCOME_GRANTED 1u
#define VE_MODELS_OUTCOME_JOINED 2u
#define VE_MODELS_OUTCOME_REFUSED 3u

typedef struct VeModelsKey {
    VeText family;
    VeText variant;
    VeText root;
} VeModelsKey;

typedef struct VeModelsReply {
    uint32_t outcome;
    uint32_t reserved;
    uint64_t claim;
    uint64_t wait_for;
    VeText code;
    VeText message;
    void *storage;
} VeModelsReply;

VE_LAYOUT(VeModelsKey, 72, 8);
VE_LAYOUT(VeModelsReply, 80, 8);

int32_t ve_models_create(uint32_t abi_revision, uint64_t *coordinator);
int32_t ve_models_begin(uint64_t coordinator, uint32_t operation, const VeModelsKey *key, VeModelsReply *reply);
int32_t ve_models_leave(uint64_t coordinator, uint64_t claim, uint32_t *abandoned);
int32_t ve_models_finish(uint64_t coordinator, uint64_t claim);
void ve_models_release(VeModelsReply *reply);
int32_t ve_models_close(uint64_t coordinator);

#endif
