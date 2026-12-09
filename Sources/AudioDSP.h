#ifndef VIHVATER_AUDIO_DSP_H
#define VIHVATER_AUDIO_DSP_H
#include <stddef.h>
// Gain is linear. PCM samples are saturated at full scale, matching recording.
void VihvaterPCMApplyGain(float *samples, size_t count, float gain);
// Returns an owned CF tap reference (released by Swift).
void *VihvaterGainTapCreate(const double *starts, const double *ends, const float *gains, size_t count);
void VihvaterGainTapSet(void *tap, size_t index, float gain);
int VihvaterGainTapFailed(void *tap);
#endif
