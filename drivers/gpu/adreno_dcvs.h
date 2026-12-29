/*
 * Adreno GPU dynamic clock and voltage scaling (DCVS) policy.
 *
 * One 50 ms window at a time, in plain C:
 *   khz         board speed table in kHz (index 0 unused)
 *   index       current speed index (1..high)
 *   percent     busy percentage during the window (0..100)
 *   down_count  consecutive windows below ADRENO_DCVS_DOWN (updated in place)
 *   high, low   highest and lowest valid speed indices
 *   hot         true when thermal throttling caps GPU speed to ADRENO_DCVS_HOT_KHZ
 */
#ifndef DARWIN_ADRENO_DCVS_H
#define DARWIN_ADRENO_DCVS_H

#include <stdbool.h>
#include <stdint.h>

#define ADRENO_DCVS_BURST_UP    88
#define ADRENO_DCVS_UP          65
#define ADRENO_DCVS_DOWN        35
#define ADRENO_DCVS_IDLE        10
#define ADRENO_DCVS_DOWN_COUNT  12
#define ADRENO_DCVS_HOT_KHZ     587000
#define ADRENO_DCVS_WINDOW_MS   50

/* Stepped ramp adapted from kieled/hakios-xnu-kernel-infiniti e9e363d8 for 5-OPP Adreno 650. */
static inline uint32_t
adreno_dcvs_next(const uint32_t *khz, uint32_t index, uint32_t percent,
    uint32_t *down_count, uint32_t high, uint32_t low, bool hot)
{
	uint32_t next = index;

	if (hot) {
		while (high > low && khz[high] > ADRENO_DCVS_HOT_KHZ) {
			high--;
		}
	}
	if (index > high) {
		next = high;
		*down_count = 0;
	} else if (percent >= ADRENO_DCVS_BURST_UP && index < high) {
		next = index + 2 <= high ? index + 2 : high;
		*down_count = 0;
	} else if (percent > ADRENO_DCVS_UP && index < high) {
		next = index + 1;
		*down_count = 0;
	} else if (percent < ADRENO_DCVS_DOWN && index > low) {
		uint32_t step = percent <= ADRENO_DCVS_IDLE ? 2u : 1u;

		*down_count += step;
		if (*down_count >= ADRENO_DCVS_DOWN_COUNT) {
			next = index - 1;
			*down_count = 0;
		}
	} else {
		*down_count = 0;
	}
	return next;
}

#endif /* DARWIN_ADRENO_DCVS_H */
