/*
 * Who gets the port's Metal device: one copy of the rules, shared by the applications' injector
 * (src/inject_alioth_metal.c) and the Metal plug-in Metal's own discovery opens with the boot-arg metal_plugin=1
 * (src/alioth_metal_plugin.m).
 *
 * Ported from xiongnemo/hakios-alioth 678f84d (src/metal_allow.h, MIT): there the rules moved out of inject_ui.c
 * unchanged. munch: the rules moved, unchanged, out of src/inject_alioth_metal.c (metal_apps= defaults to every
 * installed application, "*"; "-ID" excludes one; /redwood/etc/metal-apps; metal_flutter=1; MediaRemoteUI with
 * mrui_metal=1). Header only: static functions, so each image that includes it keeps its own copy.
 *
 * metal_apps=*         Allow all installed apps by default. A comma-separated list selects bundle IDs.
 * metal_flutter=1     Allow apps with an embedded Flutter framework outside the allow-list.
 */
#ifndef HAKIOS_METAL_ALLOW_H
#define HAKIOS_METAL_ALLOW_H

#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define METAL_DRIVER "/redwood/lib/libhakios.metal.dylib"
#define METAL_APPS_FILE "/redwood/etc/metal-apps"

/* the value of boot-arg `name` in `args` (the last one given), copied as one word into `value`; false when absent */
static bool
metal_allow_arg(const char *args, const char *name, char *value, size_t size)
{
	const size_t length = strlen(name);
	const char *p = args, *found = NULL;

	while (*(p += strspn(p, " \t")) != '\0') {
		size_t word = strcspn(p, " \t");

		if (word > length && p[length] == '=' && strncmp(p, name, length) == 0) {
			found = p + length + 1;
		}
		p += word;
	}
	if (found == NULL || size == 0) {
		return false;
	}
	size_t word = strcspn(found, " \t");

	if (word > size - 1) {
		word = size - 1;
	}
	memcpy(value, found, word);
	value[word] = '\0';
	return true;
}

/* whether `want` is one of the entries of `list`, separated by `separator` (blanks around an entry ignored) */
static bool
metal_listed(const char *want, const char *list, char separator)
{
	size_t n = strlen(want);

	for (const char *p = list; p != NULL && *p != '\0';) {
		const char *end = strchr(p, separator);
		size_t len = end != NULL ? (size_t)(end - p) : strlen(p);

		while (len != 0 && (*p == ' ' || *p == '\t')) {
			p++;
			len--;
		}
		while (len != 0 && strchr(" \t\r\n", p[len - 1]) != NULL) {
			len--;
		}
		if (len == n && strncmp(p, want, n) == 0) {
			return true;
		}
		if (end == NULL) {
			break;
		}
		p = end + 1;
	}
	return false;
}

/* whether this process is an installed application (not an extension), with its real executable path in `path` */
static bool
metal_installed_app(char path[PATH_MAX])
{
	static const char containers[] = "/private/var/containers/Bundle/Application/";
	static const char legacy[] = "/private/var/mobile/Containers/Bundle/Application/";
	char executable[PATH_MAX];
	uint32_t size = sizeof(executable);
	const char *slash;

	if (_NSGetExecutablePath(executable, &size) != 0 || realpath(executable, path) == NULL) {
		return false;
	}
	/*
	 * System Check is the one app the image puts under /Applications (alioth installs it as an IPA, into a container):
	 * its Metal tab only means something with the device apps get. metal.device failed and metal.compute was skipped.
	 */
	if (strncmp(path, "/Applications/SystemCheck.app/", sizeof("/Applications/SystemCheck.app/") - 1) == 0) {
		return true;
	}
	/*
	 * Weather's map card draws through CoreImage (WeatherMaps): without a Metal device there, it called a NULL
	 * function and the app ended (SIGSEGV, pc 0) on munch. Based on printlndarling/hakios-thyme 1e65437, which puts
	 * Weather in its Metal app scope for the same reason.
	 */
	if (strcmp(path, "/Applications/Weather.app/Weather") == 0) {
		return true;
	}
	/*
	 * Photos' editor (NeutrinoCore / CoreImage) aborts (SIGABRT) when entering Edit mode without a Metal device.
	 * Allowing MobileSlideShow through the app allow-list lets metal_apps=* provide AliothMetalDevice while
	 * keeping -com.apple.mobileslideshow available as an opt-out.
	 */
	if (strcmp(path, "/Applications/MobileSlideShow.app/MobileSlideShow") == 0) {
		return true;
	}
	if (strncmp(path, containers, sizeof(containers) - 1) != 0 &&
	    strncmp(path, legacy, sizeof(legacy) - 1) != 0) {
		return false;
	}
	slash = strrchr(path, '/');
	return slash != NULL && slash - path >= 4 && strncmp(slash - 4, ".app", 4) == 0 &&
	    strstr(path, ".appex/") == NULL;
}

/* whether the application at `path` with `bundle_id` is allowed by metal_apps=, the list file and metal_flutter=1 */
static bool
metal_allowed(const char *args, const char *path, const char *bundle_id)
{
	char apps[1024] = "*";
	char file[4096] = "";
	char flutter[8] = "";
	char refused[257];
	int fd = open(METAL_APPS_FILE, O_RDONLY | O_CLOEXEC);

	(void)metal_allow_arg(args, "metal_apps", apps, sizeof(apps));
	if (fd >= 0) {
		ssize_t got = read(fd, file, sizeof(file) - 1);

		if (got > 0) {
			file[got] = '\0';
		}
		close(fd);
	}
	snprintf(refused, sizeof(refused), "-%s", bundle_id);
	if (metal_listed(refused, apps, ',') || metal_listed(refused, file, '\n')) {
		return false;
	}
	if (metal_listed("*", apps, ',') || metal_listed("*", file, '\n') ||
	    metal_listed(bundle_id, apps, ',') || metal_listed(bundle_id, file, '\n')) {
		return true;
	}
	if (metal_allow_arg(args, "metal_flutter", flutter, sizeof(flutter)) && strcmp(flutter, "1") == 0) {
		char framework[PATH_MAX];
		const char *slash = strrchr(path, '/');
		int n = slash != NULL ? snprintf(framework, sizeof(framework), "%.*s/Frameworks/Flutter.framework/Flutter",
		    (int)(slash - path), path) : -1;

		return n > 0 && (size_t)n < sizeof(framework) && access(framework, F_OK) == 0;
	}
	return false;
}

/* this process's bundle identifier, through CoreFoundation taken by dlopen (nothing more loaded where it is unused) */
static bool
metal_application_id(char *bundle_id, CFIndex length)
{
	void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_NOW);
	CFBundleRef (*main_bundle)(void) = cf ? (CFBundleRef (*)(void))dlsym(cf, "CFBundleGetMainBundle") : NULL;
	CFStringRef (*identifier)(CFBundleRef) = cf ? (CFStringRef (*)(CFBundleRef))dlsym(cf, "CFBundleGetIdentifier") : NULL;
	Boolean (*get_string)(CFStringRef, char *, CFIndex, CFStringEncoding) =
	    cf ? (Boolean (*)(CFStringRef, char *, CFIndex, CFStringEncoding))dlsym(cf, "CFStringGetCString") : NULL;
	CFBundleRef bundle = main_bundle ? main_bundle() : NULL;
	CFStringRef value = bundle && identifier ? identifier(bundle) : NULL;

	return value != NULL && get_string != NULL && get_string(value, bundle_id, length, kCFStringEncodingUTF8);
}

enum metal_allow_answer {
	METAL_ALLOW_YES,        /* allowed: `why` may say by which rule (empty: the allow-list) */
	METAL_ALLOW_NO,         /* an application the rules refuse: `why` says so */
	METAL_ALLOW_QUIET_NO,   /* not an application at all (a daemon, an extension): nothing to say */
};

/* the applications' rules for this process, as inject_alioth_metal.c applies them; `bundle_id` filled when known */
static enum metal_allow_answer
metal_allow_application(const char *args, char *bundle_id, size_t id_size, char *why, size_t why_size)
{
	char path[PATH_MAX], mrui_metal[8] = "";
	const char *name = getprogname();
	bool mrui = name != NULL && strcmp(name, "MediaRemoteUI") == 0;

	why[0] = '\0';
	if (mrui) {
		if (!metal_allow_arg(args, "mrui_metal", mrui_metal, sizeof(mrui_metal)) || strcmp(mrui_metal, "1") != 0) {
			snprintf(why, why_size, "MediaRemoteUI without mrui_metal=1");
			return METAL_ALLOW_NO;
		}
		(void)metal_application_id(bundle_id, (CFIndex)id_size);
		snprintf(why, why_size, "mrui_metal=1, the MediaRemoteUI Metal experiment");
		return METAL_ALLOW_YES;
	}
	if (!metal_installed_app(path)) {
		return METAL_ALLOW_QUIET_NO;
	}
	if (!metal_application_id(bundle_id, (CFIndex)id_size)) {
		snprintf(why, why_size, "an application without a bundle identifier");
		return METAL_ALLOW_NO;
	}
	if (!metal_allowed(args, path, bundle_id)) {
		snprintf(why, why_size, "%s is excluded by the app allow-list (metal_apps=, %s, metal_flutter=1)", bundle_id,
		    METAL_APPS_FILE);
		return METAL_ALLOW_NO;
	}
	return METAL_ALLOW_YES;
}

#endif
