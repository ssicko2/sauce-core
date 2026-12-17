#ifndef SAUCE_AUDIO_RT_H
#define SAUCE_AUDIO_RT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Supply exclusive, float-aligned storage for frame_count * 2 samples (LRLR).
 * Valid counts fit uint32_t and the corresponding buffer fits ptrdiff_t.
 * Returns frames rendered. Remaining samples are zero, including on contention,
 * pause, stale handles and unsupported device rates (outside 8000..384000 Hz).
 * Neither function allocates or waits for a lock. */
uint32_t sauce_rt_render_interleaved(uint64_t handle, float *out_interleaved,
                                     size_t frame_count, uint32_t output_sample_rate);
uint32_t sauce_rt_is_playing(uint64_t handle);

#ifdef __cplusplus
}
#endif
#endif
