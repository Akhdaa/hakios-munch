/* 1x and 2x zoom dial buttons for single-wide rear camera (ported from xiongnemo/hakios-alioth27 650e158,
 * adapted for POCO F4 munch /dev/darwin-camera). Enabled by default with cam=5; pass cam_zoom=0 to keep
 * Apple's stock N104 ultra-wide dial, cam_zoom=2 to trace only. */
#ifndef DARWIN_CAMERA_ZOOM_H
#define DARWIN_CAMERA_ZOOM_H
#include <math.h>
#include <stdbool.h>
#include <string.h>

#define CAMERA_WIDE_BASE 2.0

static inline unsigned
camera_zoom_option(const char *args)
{
	static const char *const keys[] = { "cam_zoom=", "cam=" };
	int value[2] = { -1, -1 };

	for (const char *p = args; *p;) {
		while (*p == ' ') ++p;
		size_t n = strcspn(p, " ");
		for (unsigned k = 0; k < 2; ++k) {
			size_t l = strlen(keys[k]);
			if (n < l || memcmp(p, keys[k], l)) continue;
			if (value[k] != -1 || n != l + 1 || p[l] < '0' || p[l] > '9') return 0;
			value[k] = p[l] - '0';
		}
		p += n;
	}
	if (value[0] == -1) return value[1] == 5 ? 1u : 0u;
	return value[0] <= 2 ? (unsigned)value[0] : 0u;
}

static inline unsigned
camera_zoom_mode(void)
{
#ifdef __APPLE__
	char args[2048] = "";
	size_t size = sizeof(args) - 1;
	if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) == 0) return camera_zoom_option(args);
#endif
	return 0;
}

struct camera_zoom_points {
	double raw[3], display[3];
};

static inline bool
camera_zoom_plan(unsigned option, long mode, long device, bool simultaneous, unsigned count,
    const struct camera_zoom_points *in, struct camera_zoom_points *out)
{
	if (option != 1 || mode != 0 || simultaneous || (count != 2 && count != 3)) return false;
	double top = in->raw[count - 1];
	if (!isfinite(top) || top <= 4 || top > 16) return false;
	if (device == 2) {
		if (count != 2 || in->raw[0] != 1 || in->display[0] != 1 || in->display[1] != top) return false;
	} else if (device == 6) {
		if (count == 3 && (in->raw[0] != 1 || in->display[0] != 0.5)) return false;
		if (in->raw[count - 2] != CAMERA_WIDE_BASE || in->display[count - 2] != 1 ||
		    in->display[count - 1] != top / CAMERA_WIDE_BASE) return false;
	} else return false;
	*out = (struct camera_zoom_points) { { CAMERA_WIDE_BASE, 2 * CAMERA_WIDE_BASE, top },
	    { 1, 2, top / CAMERA_WIDE_BASE } };
	return true;
}
#endif
