/* Live Photos disable for single-stream live camera (ported from xiongnemo/hakios-alioth27 038bc6e,
 * adapted for POCO F4 munch /dev/darwin-camera). The camera delivers stills without a paired movie;
 * disabling Live Photos stops Camera.app from allocating movie pipelines and waiting for paired movies.
 * Enabled by default when cam=5 is active; pass cam_noiris=0 to restore stock behavior. */
#ifndef DARWIN_CAMERA_IRIS_H
#define DARWIN_CAMERA_IRIS_H

static bool
iris_requested(const char *args)
{
	static const char *const keys[] = { "cam_noiris=", "cam=" };
	int value[2] = { -1, -1 };

	while (*args) {
		args += strspn(args, " \t");
		size_t n = strcspn(args, " \t");
		for (unsigned k = 0; k < 2; ++k) {
			size_t l = strlen(keys[k]);
			if (n < l || memcmp(args, keys[k], l)) continue;
			if (value[k] != -1 || n != l + 1 || args[l] < '0' || args[l] > '9') return false;
			value[k] = args[l] - '0';
		}
		args += n;
	}
	return value[0] == 1 || (value[0] == -1 && value[1] == 5);
}

static bool
iris_unsupported(id self, SEL cmd)
{
	(void)self;
	(void)cmd;
	return false;
}

static bool
iris_install(bool app, bool live)
{
	static const char *const names[] = {
		"isIrisSupported", "isBackLivePhotoSupported", "isFrontLivePhotoSupported", "isLivePhotoAutoModeSupported"
	};
	Method methods[sizeof(names) / sizeof(*names)];
	unsigned count = app ? (unsigned)(sizeof(methods) / sizeof(*methods)) : 1u;

	if (!live) return false;
	for (unsigned i = 0; i < count; ++i) {
		Class cls = objc_getClass(i ? "CAMCaptureCapabilities" : "FigCaptureSourceVideoFormat");
		SEL sel = sel_registerName(names[i]);
		Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
		const char *types = m ? method_getTypeEncoding(m) : NULL;
		Class parent = cls ? class_getSuperclass(cls) : NULL;
		if (!types || strcmp(types, "B16@0:8") || (parent && class_getInstanceMethod(parent, sel) == m)) {
			say("darwin: camera noiris unchanged, no matching %s\n", names[i]);
			return false;
		}
		methods[i] = m;
	}
	for (unsigned i = 0; i < count; ++i) method_setImplementation(methods[i], (IMP)iris_unsupported);
	return true;
}

#ifdef __APPLE__
#include <sys/sysctl.h>
static void
camera_iris_install(bool app)
{
	char args[2048] = "";
	size_t size = sizeof(args) - 1;

	if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) || !iris_requested(args)) return;
	bool live = access("/dev/darwin-camera", F_OK) == 0;
	bool set = iris_install(app, live);
	say("darwin: camera noiris app=%d live=%d format=%d modes=%d\n", app, live, set, set && app);
}
#endif
#endif
