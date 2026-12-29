/* Ported from xiongnemo/darwin-alioth 89ed784 (devices/redmi-k40/overlays/userland/src/gl_osmesa.c), MIT. */
/* Copyright (c) 2025-2026 the Darwin authors */
/*
 * The OpenGL ES library behind src/eagl_app.c when that library is Mesa as tools/mk-mesa.sh builds
 * it: any of its drivers that draws into memory, reached through its off-screen interface
 * (OSMesa, given an OpenGL ES profile by tools/mesa/osmesa-es-profile.patch).
 *
 * This file is all that knows which library draws. eagl.c wants four things besides the gl*
 * functions themselves: a context of a version of OpenGL ES, that context made the calling
 * thread's, a context taken away again, and a name for the log. A library with another way to
 * its contexts gets another file like this one.
 */
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include "board/appgl.h"

/* GL/osmesa.h of Mesa */
#define OSMESA_RGBA                     0x1908
#define OSMESA_FORMAT                   0x22
#define OSMESA_DEPTH_BITS               0x30
#define OSMESA_STENCIL_BITS             0x31
#define OSMESA_PROFILE                  0x33
#define OSMESA_CONTEXT_MAJOR_VERSION    0x36
#define OSMESA_CONTEXT_MINOR_VERSION    0x37
#define OSMESA_ES_PROFILE               0x38    /* OpenGL ES 1, 2 or 3 (tools/mesa/osmesa-es-profile.patch) */
#define GL_UNSIGNED_BYTE                0x1401
#define GL_TEXTURE_2D                   0x0de1
#define GL_RENDERER                     0x1f01

typedef struct osmesa_context *OSMesaContext;
extern OSMesaContext OSMesaCreateContextAttribs(const int *attributes, OSMesaContext share);
extern unsigned char OSMesaMakeCurrent(OSMesaContext context, void *buffer, unsigned type, int width, int height);
extern void OSMesaDestroyContext(OSMesaContext context);
extern void (*OSMesaGetProcAddress(const char *name))(void);
/* Mesa's own per-thread current context, read and cleared without being looked into (forget_dead_current()) */
extern void *_mesa_glapi_get_context(void);
extern void _mesa_glapi_set_context(void *context);
extern void _mesa_glapi_set_dispatch(void *dispatch);
extern const unsigned char *glGetString(unsigned name);
extern unsigned glGetError(void);

/*
 * OSMesa draws its "window" into memory handed to it. Nothing here draws into a window (the
 * window server draws into textures of its own, see eagl.c): a few pixels will do.
 */
#define WINDOW  16

struct darwin_gl {
	OSMesaContext context;
	void *current;                  /* Mesa's context of it, as the thread's current one once made so */
	uint64_t serial;                /* never the same for two contexts, unlike their addresses */
	unsigned char window[WINDOW * WINDOW * 4];
};

/*
 * Which context this thread made current last, by serial: eagl_app.c asks it before it skips a make-current
 * (darwin_gl_is_current()). Its own check was "the same eagl as last time" by address, and an address comes back:
 * Core Image and SceneKit free contexts on one queue's thread while another still has them current, and when the
 * next context lands where the freed one was, that thread went on calling through the dead context's dispatch
 * table -- Mesa's gl* tail-call through it, so pc 0 with our wrapper as the caller (GPU tab coreimage.default and
 * scenekit.gles2, 2026-11-09, logs/112310, 115914, 121056, 131443; the wrapper's own pointers were all intact).
 */
static uint64_t gl_serials;
static __thread uint64_t thread_serial;
static int flush_why;                   /* (W11 A3) darwin_FD_FLUSH_WHY is set: frame ends are told to freedreno */
static int reopen_sysmem;               /* (W11) darwin_FD_REOPEN_SYSMEM is set: the same */

/*
 * Every context alive, by Mesa's own pointer (what the thread's current one is). A thread whose current context is
 * not among them has a freed one current: Mesa's next make-current there reads it to flush it, and faults --
 * SceneKit's display link in -[SCNRenderer _installContext] -> -[EAGLContext dealloc] of the context it let go of
 * (GPU Check scenekit.default, again on 2026-11-08 16:15, after app_settle() had closed the ways we knew of).
 * Such a thread's current context is forgotten first, without Mesa looking into it.
 */
#define LIVE    64
static struct darwin_gl *live[LIVE];
static pthread_mutex_t live_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned forgotten;

/* a line on the console, where eagl.c's go too (an application's standard error goes nowhere) */
static void
gl_say(const char *format, ...)
{
	static int console = -2;
	char line[256];
	va_list ap;
	int n;

	if (console == -2) {
		console = open("/dev/console", O_WRONLY);
	}
	va_start(ap, format);
	n = vsnprintf(line, sizeof(line), format, ap);
	va_end(ap);
	if (n > 0) {
		(void)write(console >= 0 ? console : 2, line, (size_t)(n < (int)sizeof(line) ? n : (int)sizeof(line) - 1));
	}
}

static void
forget_dead_current(void)
{
	void *current = _mesa_glapi_get_context();
	bool alive = current == NULL;

	if (alive) {
		return;
	}
	pthread_mutex_lock(&live_lock);
	for (unsigned i = 0; i < LIVE && !alive; i++) {
		alive = live[i] != NULL && live[i]->current == current;
	}
	pthread_mutex_unlock(&live_lock);
	if (!alive) {
		_mesa_glapi_set_context(NULL);
		_mesa_glapi_set_dispatch(NULL);
		thread_serial = 0;
		if (forgotten++ < 8) {
			gl_say("darwin-appgl: %s: a freed context was this thread's current one (%p, thread %p): forgotten\n",
			    getprogname(), current, (void *)pthread_self());
		}
	}
}

static int
boot_arg_number(const char *args, const char *key)
{
	size_t length = strlen(key);
	int value = -1;

	for (const char *p = args; *(p += strspn(p, " \t")) != '\0';) {
		size_t word = strcspn(p, " \t");

		if (word >= length && strncmp(p, key, length) == 0) {
			value = word == length + 1 && (p[length] == '0' || p[length] == '1') ? p[length] - '0' : -1;
		}
		p += word;
	}
	return value;
}

/* Mesa can create the final directory. Check the existing directory or its parent first. */
static bool
ramfs_cache_dir(const char *path)
{
	struct statfs fs;
	struct stat st;
	char parent[PATH_MAX];

	if (path[0] != '/' || strlen(path) >= sizeof(parent)) {
		return false;
	}
	if (lstat(path, &st) == 0) {
		return S_ISDIR(st.st_mode) && statfs(path, &fs) == 0 && strcmp(fs.f_fstypename, "ramfs") == 0;
	}
	if (errno != ENOENT) {
		return false;
	}
	strlcpy(parent, path, sizeof(parent));
	char *leaf = strrchr(parent, '/');

	*leaf = '\0';
	return statfs(parent, &fs) == 0 && strcmp(fs.f_fstypename, "ramfs") == 0;
}

/*
 * (W11) Boot-arg KEY=1 (every process with our OpenGL ES) or KEY=NAME (the processes whose name has NAME in it): this
 * process is meant. KEY=0: it is not. KEY not there: `dflt` (1 for a switch that is on by default). `key` ends in '='.
 */
static int
boot_arg_for_process(const char *args, const char *key, int dflt)
{
	const char *at = strstr(args, key);
	char name[64] = "";
	size_t n = 0;

	if (at == NULL || (at != args && at[-1] != ' ')) {
		return dflt;
	}
	at += strlen(key);
	while (n + 1 < sizeof(name) && at[n] != 0 && at[n] != ' ') {
		name[n] = at[n];
		n++;
	}
	name[n] = 0;
	return strcmp(name, "1") == 0 || (n != 0 && strcmp(name, "0") != 0 && strstr(getprogname(), name) != NULL);
}

/*
 * (the K40's, 11-16) Mesa's shader disk cache (tools/mesa/ir3-disk-cache-darwin.patch) for this process, before the
 * first context makes the screen: in the process's own Library/Caches (an application's container, a daemon's home),
 * 64 MB at most -- the data volume is in memory. Boot-arg mesa_cache=0: none.
 */
static void
shader_cache_env_once(void)
{
	char args[1024] = "", dir[PATH_MAX];
	size_t len = sizeof(args) - 1;
	struct statfs fs;

	if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) != 0) {
		args[0] = 0;
	}
	/* Init can save ramfs to flash with var_store=1. Reject even conflicting settings. */
	bool ram_data = strstr(args, "var_store=1") == NULL &&
	    statfs("/private/var", &fs) == 0 && strcmp(fs.f_fstypename, "ramfs") == 0;
	/*
	 * gl_gpu_trace=NAME: freedreno's GPU timestamps around every render pass of the processes whose
	 * name has NAME in it (1: every one) -- Mesa's u_trace "print", only render_pass, binning_ib, render_gmem /
	 * render_sysmem and flush_batch, as metal_gpu_trace=1 for Metal -- into /var/tmp/gputrace-PROGRAM-PID.txt: the
	 * compositor's GPU time a pass while the screen moves (tools/gputrace-report.py). A test road.
	 */
	const char *trace = strstr(args, "gl_gpu_trace=");

	if (trace != NULL && ram_data && statfs("/var/tmp", &fs) == 0 && strcmp(fs.f_fstypename, "ramfs") == 0 &&
	    getenv("MESA_GPU_TRACES") == NULL) {
		char name[64] = "", file[160];
		size_t n = 0;

		trace += strlen("gl_gpu_trace=");
		while (n + 1 < sizeof(name) && trace[n] != 0 && trace[n] != ' ') {
			name[n] = trace[n];
			n++;
		}
		name[n] = 0;
		if (strcmp(name, "1") == 0 || (n != 0 && strstr(getprogname(), name) != NULL)) {
			snprintf(file, sizeof(file), "/var/tmp/gputrace-%s-%d.txt", getprogname(), (int)getpid());
			setenv("MESA_GPU_TRACES", "print", 0);
			setenv("MESA_GPU_TRACEFILE", file, 0);
			setenv("FD_GPU_TRACEPOINT", "-all,render_pass,binning_ib,render_gmem,render_sysmem,flush_batch", 0);
		}
	}
	/* (2026-12-08, W9 B2b) gl_nodefer=1: freedreno sends every submit at once instead of merging small ones
	 * (tools/mesa/fd-nodefer.patch, darwin_FD_NODEFER) -- the compositor's frame ends wait less, for a few more ioctls */
	if (strstr(args, "gl_nodefer=1") != NULL) {
		setenv("darwin_FD_NODEFER", "1", 0);
	}
	/* (2026-12-10, W11 A2) gl_state_stream=1: freedreno streams each draw's state groups out of the submit's own BOs --
	 * no BO reference and release per group, no table lookup for the BO it appended last, the BO tables made their
	 * size at once (tools/mesa/fd-state-stream.patch, darwin_FD_STATE_STREAM; Metal's metal_state_stream=1): the
	 * compositor's BO churn, ~7 % of backboardd (12-10). Read at freedreno's first submit, after this. Off by default */
	const char *stream = strstr(args, "gl_state_stream=1");
	if (stream != NULL && (stream == args || stream[-1] == ' ')) {
		setenv("darwin_FD_STATE_STREAM", "1", 0);
	}
	/* (2026-12-08, W9 B3a) gl_ir3_threads=N (1-16): so many ir3 compile threads for OpenGL ES instead of half the
	 * processors online (tools/mesa/ir3-compile-threads.patch, darwin_IR3_THREADS; Metal's metal_ir3_threads) */
	const char *thr = strstr(args, "gl_ir3_threads=");
	if (thr != NULL && (thr == args || thr[-1] == ' ')) {
		int n = atoi(thr + strlen("gl_ir3_threads="));
		if (n >= 1 && n <= 16) {
			char value[8];
			snprintf(value, sizeof(value), "%d", n);
			setenv("darwin_IR3_THREADS", value, 0);
		}
	}
	/* (2026-12-10, W11 A3) gl_flush_why=1 (every process with our OpenGL ES) or gl_flush_why=NAME (the processes whose
	 * name has NAME in it, as gl_gpu_trace): freedreno says about every 5 s why batches were flushed in the middle of
	 * frames -- which batch drew what another one read -- in "fd-flush-why:" lines on the console
	 * (tools/mesa/fd-flush-why.patch, darwin_FD_FLUSH_WHY); frames are counted at eagl.c's frame ends
	 * (darwin_gl_frame_done()). A diagnostic: nothing is drawn differently. Off by default */
	if (boot_arg_for_process(args, "gl_flush_why=", 0)) {
		setenv("darwin_FD_FLUSH_WHY", "1", 0);
	}
	flush_why = getenv("darwin_FD_FLUSH_WHY") != NULL;
	/* (2026-12-10, W11) gl_reopen_sysmem=1 (every process with our OpenGL ES) or gl_reopen_sysmem=NAME (the processes
	 * whose name has NAME in it): a batch that goes on drawing on a colour buffer whose earlier batch was flushed in
	 * this frame because another batch read or wrote what it drew -- and that needs those pixels -- is rendered in
	 * system memory instead of GMEM: no restore of the buffer into the tiles, no second store, no binning pass
	 * (tools/mesa/fd-reopen-sysmem.patch, darwin_FD_REOPEN_SYSMEM; GMEM kept for multisampling, and for framebuffer
	 * fetch unless gl_fbfetch_sysmem). backboardd's main framebuffer is split ~5 times a frame by CoreAnimation's effects (gl_flush_why,
	 * 2026-12-10). Frames end at eagl.c's frame ends (darwin_gl_frame_done()). On by default since 2026-12-12 (the
	 * owner; with gl_fbfetch_sysmem: pixels identical, the compositor's GPU time -5..-14 %); gl_reopen_sysmem=0 off */
	if (boot_arg_for_process(args, "gl_reopen_sysmem=", 1)) {
		setenv("darwin_FD_REOPEN_SYSMEM", "1", 0);
	}
	reopen_sysmem = getenv("darwin_FD_REOPEN_SYSMEM") != NULL;
	/* (2026-12-11, W11) gl_restore_sysmem_draws=N (1-4096): ANY batch that would restore a colour buffer into GMEM and
	 * has N draws or fewer is rendered in system memory, not only one that continues a split -- e.g. the frame's first
	 * batch on a target drawing over the last frame's pixels (tools/mesa/fd-reopen-sysmem.patch,
	 * darwin_FD_RESTORE_SYSMEM_DRAWS; GMEM kept for the same batches as with gl_reopen_sysmem). Every process with our
	 * OpenGL ES. Off by default */
	/* (2026-12-11, W11) gl_fbfetch_sysmem=1 or =NAME: a batch that reads the framebuffer in its shader (CoreAnimation's
	 * blend modes; framebuffer fetch kept ~12 of Control Center's ~15 GMEM restores a frame in GMEM) may be moved to
	 * system memory by gl_reopen_sysmem / gl_restore_sysmem_draws -- by nothing else, and not when multisampled
	 * (tools/mesa/fd-reopen-sysmem.patch, darwin_FD_FBFETCH_SYSMEM). On by default since 2026-12-12 (the owner);
	 * gl_fbfetch_sysmem=0 off */
	if (boot_arg_for_process(args, "gl_fbfetch_sysmem=", 1)) {
		setenv("darwin_FD_FBFETCH_SYSMEM", "1", 0);
	}
	const char *rsd = strstr(args, "gl_restore_sysmem_draws=");
	if (rsd != NULL && (rsd == args || rsd[-1] == ' ')) {
		int n = atoi(rsd + strlen("gl_restore_sysmem_draws="));
		if (n >= 1 && n <= 4096) {
			char value[8];
			snprintf(value, sizeof(value), "%d", n);
			setenv("darwin_FD_RESTORE_SYSMEM_DRAWS", value, 0);
		}
	}
	/* (2026-12-08, W9 B1) mesa_cache_files=1: Mesa's multi-file cache (one file per entry) in place of its database,
	 * the default, whose every read and write takes a process mutex and two exclusive flocks (util/mesa_cache_db.c);
	 * the AIR translation cache was 2.7x slower on that database (b98). Off by default. */
	if (strstr(args, "mesa_cache_files=1") != NULL) {
		setenv("MESA_DISK_CACHE_MULTI_FILE", "1", 0);
	}
	if (boot_arg_number(args, "mesa_cache=") != 1 || !ram_data) {
		setenv("MESA_SHADER_CACHE_DISABLE", "true", 1);
		return;
	}
	const char *home = getenv("HOME");
	const char *cache_dir = getenv("MESA_SHADER_CACHE_DIR");

	if (cache_dir == NULL && home != NULL && home[0] != 0) {
		int n = snprintf(dir, sizeof(dir), "%s/Library/Caches/darwin-mesa", home);

		if (n > 0 && (size_t)n < sizeof(dir)) {
			cache_dir = dir;
		}
	}
	if (cache_dir == NULL || !ramfs_cache_dir(cache_dir) ||
	    (cache_dir == dir && setenv("MESA_SHADER_CACHE_DIR", dir, 0) != 0)) {
		setenv("MESA_SHADER_CACHE_DISABLE", "true", 1);
		return;
	}
	setenv("MESA_SHADER_CACHE_MAX_SIZE", "64M", 0);
	if (getenv("MESA_GLSL_CACHE_DISABLE") == NULL) {
		setenv("MESA_SHADER_CACHE_DISABLE", "false", 0);
	}
}

static void
shader_cache_env(void)
{
	static pthread_once_t once = PTHREAD_ONCE_INIT;

	pthread_once(&once, shader_cache_env_once);
}

struct darwin_gl *
darwin_gl_create_shared(int version, struct darwin_gl *share)
{
	const int attributes[] = {
		OSMESA_FORMAT, OSMESA_RGBA, OSMESA_DEPTH_BITS, 24, OSMESA_STENCIL_BITS, 8,
		OSMESA_PROFILE, OSMESA_ES_PROFILE, OSMESA_CONTEXT_MAJOR_VERSION, version, OSMESA_CONTEXT_MINOR_VERSION, 0,
		0
	};
	struct darwin_gl *gl = calloc(1, sizeof(*gl));

	shader_cache_env();
	if (gl != NULL &&
	    (gl->context = OSMesaCreateContextAttribs(attributes, share != NULL ? share->context : NULL)) == NULL) {
		free(gl);
		gl = NULL;
	}
	if (gl != NULL) {
		gl->serial = __atomic_add_fetch(&gl_serials, 1, __ATOMIC_RELAXED);
		pthread_mutex_lock(&live_lock);
		for (unsigned i = 0; i < LIVE; i++) {
			if (live[i] == NULL) {
				live[i] = gl;
				break;
			}
		}
		pthread_mutex_unlock(&live_lock);
	}
	return gl;
}

struct darwin_gl *
darwin_gl_create(int version)
{
	return darwin_gl_create_shared(version, NULL);
}

int
darwin_gl_make_current(struct darwin_gl *gl)
{
	int done;

	forget_dead_current();
	if (gl == NULL) {
		thread_serial = 0;
		return OSMesaMakeCurrent(NULL, NULL, 0, 0, 0);
	}
	done = OSMesaMakeCurrent(gl->context, gl->window, GL_UNSIGNED_BYTE, WINDOW, WINDOW);
	if (done) {
		gl->current = _mesa_glapi_get_context();
		thread_serial = gl->serial;
	} else {
		thread_serial = 0;
	}
	return done;
}

int
darwin_gl_has_current(void)
{
	return _mesa_glapi_get_context() != NULL;
}

int
darwin_gl_is_current(const struct darwin_gl *gl)
{
	return gl != NULL && gl->serial != 0 && thread_serial == gl->serial && gl->current != NULL &&
	       _mesa_glapi_get_context() == gl->current;
}

void
darwin_gl_destroy(struct darwin_gl *gl)
{
	pthread_mutex_lock(&live_lock);
	for (unsigned i = 0; i < LIVE; i++) {
		if (live[i] == gl) {
			live[i] = NULL;
		}
	}
	pthread_mutex_unlock(&live_lock);
	forget_dead_current();          /* (Mesa makes the dying one current, then the thread's one before it again) */
	OSMesaDestroyContext(gl->context);
	free(gl);
}

const char *
darwin_gl_library(void)
{
	return "Mesa, off-screen (OSMesa)";
}

/*
 * OES_EGL_image, with the IOSurface's ID as the image (tools/mesa/freedreno-darwin.patch: the
 * kernel's GPU driver makes a buffer of the surface's memory). The drivers that draw in memory
 * of their own with this processor are not asked: they refuse every time.
 */
int
darwin_gl_surface_texture(struct darwin_gl *gl, uint32_t surface)
{
	static void (*image_target)(unsigned target, void *image);
	static int asked, software;

	(void)gl;
	if (!asked) {
		const char *renderer = (const char *)glGetString(GL_RENDERER);

		asked = 1;
		image_target = (void (*)(unsigned, void *))OSMesaGetProcAddress("glEGLImageTargetTexture2DOES");
		software = renderer == NULL || strstr(renderer, "softpipe") != NULL || strstr(renderer, "llvmpipe") != NULL;
	}
	if (image_target == NULL || software) {
		return 0;
	}
	while (glGetError() != 0) {
	}
	image_target(GL_TEXTURE_2D, (void *)(uintptr_t)surface);
	return glGetError() == 0;
}

#define GL_RGBA                         0x1908
#define GL_BGRA_EXT                     0x80e1
#define GL_EXTENSIONS                   0x1f03
#define GL_PACK_ALIGNMENT               0x0d05
#define GL_UNPACK_ALIGNMENT             0x0cf5
#define GL_TEXTURE_BINDING_2D           0x8069
#define GL_FRAMEBUFFER_OES              0x8d40
#define GL_RENDERBUFFER_OES             0x8d41
#define GL_RENDERBUFFER_WIDTH_OES       0x8d42
#define GL_RENDERBUFFER_HEIGHT_OES      0x8d43
#define GL_COLOR_ATTACHMENT0_OES        0x8ce0
#define GL_FRAMEBUFFER_COMPLETE_OES     0x8cd5
#define GL_FRAMEBUFFER_BINDING_OES      0x8ca6
#define GL_RENDERBUFFER_BINDING_OES     0x8ca7

static unsigned char (*osmesa_copy)(unsigned renderbuffer, unsigned texture, unsigned char flip);
static void (*gl_bind_fb)(unsigned target, unsigned fb);
static void (*gl_gen_fb)(int n, unsigned *fbs);
static void (*gl_del_fb)(int n, const unsigned *fbs);
static void (*gl_fb_rb)(unsigned target, unsigned attachment, unsigned rbtarget, unsigned rb);
static void (*gl_bind_rb)(unsigned target, unsigned rb);
static void (*gl_get_rb_iv)(unsigned target, unsigned pname, int *params);
static unsigned (*gl_check_fb)(unsigned target);
static void (*gl_get_iv)(unsigned pname, int *params);
static void (*gl_pixel_storei)(unsigned pname, int param);
static void (*gl_read_pixels)(int x, int y, int width, int height, unsigned format, unsigned type, void *pixels);
static void (*gl_bind_tex)(unsigned target, unsigned texture);
static void (*gl_tex_sub2d)(unsigned target, int level, int xoff, int yoff, int width, int height, unsigned format,
    unsigned type, const void *pixels);

static void *
mesa_proc(void *mesa, const char *a, const char *b)
{
	void *fn = (void *)OSMesaGetProcAddress(a);

	if (fn == NULL && b != NULL) {
		fn = (void *)OSMesaGetProcAddress(b);
	}
	if (fn == NULL && mesa != NULL) {
		fn = dlsym(mesa, a);
		if (fn == NULL && b != NULL) {
			fn = dlsym(mesa, b);
		}
	}
	return fn;
}

static void
find_osmesa_copy(void)
{
	/* The existing munch Mesa dylib can be linked without Alioth's ES1 blit export. */
	void *mesa = dlopen("/darwin/lib/libOSMesa.8.dylib", RTLD_NOLOAD | RTLD_LAZY | RTLD_FIRST);

	if (mesa != NULL) {
		osmesa_copy = (unsigned char (*)(unsigned, unsigned, unsigned char))dlsym(mesa, "OSMesaDarwinCopy");
	}
	gl_bind_fb = mesa_proc(mesa, "glBindFramebufferOES", "glBindFramebuffer");
	gl_gen_fb = mesa_proc(mesa, "glGenFramebuffersOES", "glGenFramebuffers");
	gl_del_fb = mesa_proc(mesa, "glDeleteFramebuffersOES", "glDeleteFramebuffers");
	gl_fb_rb = mesa_proc(mesa, "glFramebufferRenderbufferOES", "glFramebufferRenderbuffer");
	gl_bind_rb = mesa_proc(mesa, "glBindRenderbufferOES", "glBindRenderbuffer");
	gl_get_rb_iv = mesa_proc(mesa, "glGetRenderbufferParameterivOES", "glGetRenderbufferParameteriv");
	gl_check_fb = mesa_proc(mesa, "glCheckFramebufferStatusOES", "glCheckFramebufferStatus");
	gl_get_iv = mesa_proc(mesa, "glGetIntegerv", NULL);
	gl_pixel_storei = mesa_proc(mesa, "glPixelStorei", NULL);
	gl_read_pixels = mesa_proc(mesa, "glReadPixels", NULL);
	gl_bind_tex = mesa_proc(mesa, "glBindTexture", NULL);
	gl_tex_sub2d = mesa_proc(mesa, "glTexSubImage2D", NULL);
	if (mesa != NULL) {
		dlclose(mesa);
	}
}

static pthread_mutex_t copy_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned char *copy_buf;
static size_t copy_cap;

static int
es1_copy_fallback(unsigned renderbuffer, unsigned texture, int flip)
{
	int prev_fb = 0, prev_rb = 0, prev_tex = 0, prev_pack = 4, prev_unpack = 4;
	int w = 0, h = 0;
	unsigned tmp_fb = 0, fmt = GL_RGBA;
	const char *ext;
	size_t row, need;
	int ok = 0;

	if (gl_bind_fb == NULL || gl_gen_fb == NULL || gl_del_fb == NULL || gl_fb_rb == NULL || gl_bind_rb == NULL ||
	    gl_get_rb_iv == NULL || gl_check_fb == NULL || gl_get_iv == NULL || gl_pixel_storei == NULL ||
	    gl_read_pixels == NULL || gl_bind_tex == NULL || gl_tex_sub2d == NULL) {
		return 0;
	}
	gl_get_iv(GL_FRAMEBUFFER_BINDING_OES, &prev_fb);
	gl_get_iv(GL_RENDERBUFFER_BINDING_OES, &prev_rb);
	gl_get_iv(GL_TEXTURE_BINDING_2D, &prev_tex);
	gl_get_iv(GL_PACK_ALIGNMENT, &prev_pack);
	gl_get_iv(GL_UNPACK_ALIGNMENT, &prev_unpack);

	gl_bind_rb(GL_RENDERBUFFER_OES, renderbuffer);
	gl_get_rb_iv(GL_RENDERBUFFER_OES, GL_RENDERBUFFER_WIDTH_OES, &w);
	gl_get_rb_iv(GL_RENDERBUFFER_OES, GL_RENDERBUFFER_HEIGHT_OES, &h);
	if (w <= 0 || h <= 0) {
		goto restore_rb;
	}
	row = (size_t)w * 4;
	if ((size_t)h > SIZE_MAX / row) {
		goto restore_rb;
	}
	need = row * (size_t)h;
	ext = (const char *)glGetString(GL_EXTENSIONS);
	if (ext != NULL && strstr(ext, "GL_EXT_read_format_bgra") != NULL &&
	    strstr(ext, "GL_EXT_texture_format_BGRA8888") != NULL) {
		fmt = GL_BGRA_EXT;
	}

	pthread_mutex_lock(&copy_lock);
	if (copy_cap < need) {
		unsigned char *grown = realloc(copy_buf, need);

		if (grown == NULL) {
			pthread_mutex_unlock(&copy_lock);
			goto restore_rb;
		}
		copy_buf = grown;
		copy_cap = need;
	}
	while (glGetError() != 0) {
	}
	gl_gen_fb(1, &tmp_fb);
	if (tmp_fb == 0) {
		pthread_mutex_unlock(&copy_lock);
		goto restore_rb;
	}
	gl_bind_fb(GL_FRAMEBUFFER_OES, tmp_fb);
	gl_fb_rb(GL_FRAMEBUFFER_OES, GL_COLOR_ATTACHMENT0_OES, GL_RENDERBUFFER_OES, renderbuffer);
	if (gl_check_fb(GL_FRAMEBUFFER_OES) != GL_FRAMEBUFFER_COMPLETE_OES) {
		goto out_fb;
	}
	gl_pixel_storei(GL_PACK_ALIGNMENT, 4);
	gl_read_pixels(0, 0, w, h, fmt, GL_UNSIGNED_BYTE, copy_buf);
	if (glGetError() != 0) {
		goto out_fb;
	}
	if (flip != 0 && h > 1) {
		for (int y = 0; y < h / 2; y++) {
			unsigned char *top = copy_buf + row * (size_t)y;
			unsigned char *bot = copy_buf + row * (size_t)(h - 1 - y);
			for (size_t x = 0; x < row; x++) {
				unsigned char t = top[x];

				top[x] = bot[x];
				bot[x] = t;
			}
		}
	}
	gl_bind_tex(GL_TEXTURE_2D, texture);
	gl_pixel_storei(GL_UNPACK_ALIGNMENT, 4);
	gl_tex_sub2d(GL_TEXTURE_2D, 0, 0, 0, w, h, fmt, GL_UNSIGNED_BYTE, copy_buf);
	if (glGetError() == 0) {
		ok = 1;
	}

 out_fb:
	gl_bind_fb(GL_FRAMEBUFFER_OES, (unsigned)prev_fb);
	gl_del_fb(1, &tmp_fb);
	pthread_mutex_unlock(&copy_lock);
	gl_bind_tex(GL_TEXTURE_2D, (unsigned)prev_tex);
	gl_pixel_storei(GL_PACK_ALIGNMENT, prev_pack);
	gl_pixel_storei(GL_UNPACK_ALIGNMENT, prev_unpack);
 restore_rb:
	gl_bind_rb(GL_RENDERBUFFER_OES, (unsigned)prev_rb);
	return ok;
}

int
darwin_gl_copy(struct darwin_gl *gl, unsigned renderbuffer, unsigned texture, int flip)
{
	static pthread_once_t once = PTHREAD_ONCE_INIT;

	(void)gl;
	pthread_once(&once, find_osmesa_copy);
	if (osmesa_copy != NULL) {
		return osmesa_copy(renderbuffer, texture, flip != 0);
	}
	return es1_copy_fallback(renderbuffer, texture, flip);
}

void
darwin_gl_frame_done(void)
{
	(void)flush_why;
	(void)reopen_sysmem;
}
