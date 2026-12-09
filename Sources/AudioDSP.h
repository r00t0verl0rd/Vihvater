#ifndef VIHVATER_AUDIO_DSP_H
#define VIHVATER_AUDIO_DSP_H
#include <stddef.h>
// Gain is linear. PCM samples are saturated at full scale, matching recording.
void VihvaterPCMApplyGain(float *samples, size_t count, float gain);
// Allocation-free peak scanning and single-producer/single-consumer mailbox.
float VihvaterPCMPeak(const float *samples, size_t count);
void *VihvaterPeakCreate(void);
void VihvaterPeakDestroy(void *meter);
void VihvaterPeakPush(void *meter, float peak);
// Returns -1 when no new buffer has arrived.
float VihvaterPeakTake(void *meter);
// Returns an owned CF tap reference (released by Swift).
void *VihvaterGainTapCreate(const double *starts, const double *ends, const float *gains, size_t count);
void VihvaterGainTapSet(void *tap, size_t index, float gain);
int VihvaterGainTapFailed(void *tap);
#endif
