/* Keep synchronous legacy radio reads and locationd self-queries bounded. */
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/thread_status.h>
#include <pthread.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/sysctl.h>
#include <time.h>
#include <string.h>

#include "gnss_bootargs.h"

/* libSystem APIs omitted by the iOS 16.5 SDK. */
typedef void *MunchXPC;
extern char _xpc_error_connection_interrupted;
extern const char *xpc_connection_get_name(MunchXPC connection);
extern const char *xpc_dictionary_get_string(MunchXPC message, const char *key);
extern MunchXPC xpc_retain(MunchXPC object);
extern MunchXPC xpc_connection_send_message_with_reply_sync(MunchXPC connection, MunchXPC message);
extern void xpc_connection_send_message_with_reply(MunchXPC connection, MunchXPC message,
    dispatch_queue_t queue, void (^handler)(MunchXPC));

static dispatch_semaphore_t pending_radio;
static dispatch_semaphore_t pending_self;

/*
 * (2026-12-13) app_hang_trace: an application whose main thread does not answer for 3 s has its main thread's stack
 * told (once or twice a process) -- the image and the nearest symbol of each frame -- so that a watchdog kill
 * (0x8badf00d, System Check's Sensor and GPS tabs) shows where it waited. app_hang_trace=0 turns it off.
 */
static mach_port_t hang_main;
/* (the same tracer as inject_motion.c's, for locationd itself: whose main thread stops answering CoreLocation) */
static atomic_uint hang_beat;

static void
hang_tell_thread(mach_port_t hang_thread, unsigned index)
{
	arm_thread_state64_t state;
	mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
	uintptr_t pcs[48];
	unsigned n = 0;

	if (thread_suspend(hang_thread) != KERN_SUCCESS) {
		return;
	}
	if (thread_get_state(hang_thread, ARM_THREAD_STATE64, (thread_state_t)&state, &count) == KERN_SUCCESS) {
		uintptr_t fp = (uintptr_t)arm_thread_state64_get_fp(state);

		pcs[n++] = (uintptr_t)arm_thread_state64_get_pc(state);
		pcs[n++] = (uintptr_t)arm_thread_state64_get_lr(state);
		/* (frame records: [fp] the caller's fp, [fp + 8] the return address; the main thread's stack is ours to read) */
		for (unsigned i = 0; i < 40 && fp != 0 && (fp & 7) == 0 && n < 48; i++) {
			uintptr_t next = ((uintptr_t *)fp)[0], ret = ((uintptr_t *)fp)[1];

			if (ret == 0) {
				break;
			}
			pcs[n++] = ret & 0x0000000fffffffffull;
			if (next <= fp) {
				break;
			}
			fp = next;
		}
	}
	thread_resume(hang_thread);
	for (unsigned i = 0; i < n; i++) {
		Dl_info info;

		if (dladdr((void *)pcs[i], &info) != 0 && info.dli_fname != NULL) {
			const char *image = strrchr(info.dli_fname, '/');

			dprintf(STDERR_FILENO, "munch-locationd: hang: t%u #%u %s+%#lx %s+%lu\n", index, i, image ? image + 1 : info.dli_fname,
			    (unsigned long)(pcs[i] - (uintptr_t)info.dli_fbase), info.dli_sname ? info.dli_sname : "?",
			    info.dli_saddr ? (unsigned long)(pcs[i] - (uintptr_t)info.dli_saddr) : 0ul);
		} else {
			dprintf(STDERR_FILENO, "munch-locationd: hang: t%u #%u ? %#lx\n", index, i, (unsigned long)pcs[i]);
		}
	}
}

/* every thread of the process: the main thread waits on a queue, and the thread holding that queue is the one to see */
static void
hang_tell_stack(void)
{
	thread_act_array_t threads;
	mach_msg_type_number_t count = 0;
	mach_port_t self = mach_thread_self();

	if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) {
		return;
	}
	for (mach_msg_type_number_t t = 0; t < count && t < 40; t++) {
		if (threads[t] != self) {
			dprintf(STDERR_FILENO, "munch-locationd: hang: thread %u%s\n", t, threads[t] == hang_main ? " (main)" : "");
			hang_tell_thread(threads[t], t);
		}
		mach_port_deallocate(mach_task_self(), threads[t]);
	}
	mach_port_deallocate(mach_task_self(), self);
	vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(threads[0]));
}

static void *
hang_watch(__unused void *unused)
{
	unsigned told = 0;

	for (;;) {
		unsigned before = atomic_load(&hang_beat);

		dispatch_async(dispatch_get_main_queue(), ^{ atomic_fetch_add(&hang_beat, 1); });
		sleep(3);
		if (atomic_load(&hang_beat) == before && told < 1) {
			told++;
			dprintf(STDERR_FILENO, "munch-locationd: hang: the main thread has not answered for 3 s; its stack:\n");
			hang_tell_stack();
			sleep(5);
		}
	}
	return NULL;
}

static void
hang_trace_start(void)
{
	char args[2048] = { 0 };
	size_t size = sizeof(args) - 1;
	pthread_t thread;

	if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) == 0 && strstr(args, "app_hang_trace=0") != NULL) {
		return;
	}
	if (strcmp(getprogname(), "SpringBoard") == 0 || strcmp(getprogname(), "backboardd") == 0) {
		return;
	}
	hang_main = mach_thread_self();
	if (pthread_create(&thread, NULL, hang_watch, NULL) == 0) {
		pthread_detach(thread);
	}
}

__attribute__((constructor)) static void
enable_locationd_timeout(void)
{
	if (pthread_main_np()) {
		hang_trace_start();
	}
	char args[4096] = {0};
	size_t size = sizeof(args) - 1;
	if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) == 0 &&
	    boot_arg_number(args, "munch_commcenter=") == 1) {
		pending_radio = dispatch_semaphore_create(4);
		pending_self = dispatch_semaphore_create(4);
	}
}

static int
legacy_radio_read(const char *name, MunchXPC message)
{
	if (strcmp(name, "com.apple.commcenter.xpc") != 0) {
		return 0;
	}
	const char *request = xpc_dictionary_get_string(message, "kRequest");
	return request != NULL && (strcmp(request, "kRegistrationGetProperty") == 0 ||
	    strcmp(request, "kRadioModuleGetProperty") == 0 ||
	    strcmp(request, "kCellMonitorGetCellInfo") == 0);
}

static MunchXPC
locationd_sync_reply(MunchXPC connection, MunchXPC message)
{
	if (pending_radio == NULL) {
		return xpc_connection_send_message_with_reply_sync(connection, message);
	}
	const char *name = xpc_connection_get_name(connection);
	dispatch_semaphore_t pending;
	if (name != NULL && strcmp(name, "com.apple.locationd.synchronous") == 0) {
		/*
		 * (2026-12-13, run20) locationd asking its own synchronous service from inside (CLClientRetrieveLocation ->
		 * CLGetStatusBarIconState on a worker queue) while its main thread, which answers that service, waits in
		 * LocationSupport's dispatch_sync for the same queue: a deadlock that the 2 s bound only stretched (each
		 * queued block waited again; System Check, Map and Settings' Location pages hung on locationd). The
		 * self-query is answered at once as an interrupted connection, as it was after the 2 s anyway.
		 */
		static atomic_uint refused;
		if (atomic_fetch_add_explicit(&refused, 1, memory_order_relaxed) < 8) {
			dprintf(STDERR_FILENO, "munch-locationd: a self-query to the synchronous service answered at once (no wait)\n");
		}
		(void)pending_self;
		return xpc_retain(&_xpc_error_connection_interrupted);
	} else if (name != NULL && legacy_radio_read(name, message)) {
		pending = pending_radio;
	} else {
		/* Keep native synchronous delivery for TCC, HealthKit and other dependencies; only say which are slow. */
		const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		MunchXPC reply = xpc_connection_send_message_with_reply_sync(connection, message);
		const uint64_t took = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1000000ull;
		static atomic_uint slow;
		if (took >= 1000 && atomic_fetch_add_explicit(&slow, 1, memory_order_relaxed) < 32) {
			dprintf(STDERR_FILENO, "munch-locationd: sync call to %s took %llu ms\n", name ? name : "(anonymous)",
			    (unsigned long long)took);
		}
		return reply;
	}

	/* Unanswered callbacks keep their slots until XPC delivers a reply or an error. */
	if (dispatch_semaphore_wait(pending, DISPATCH_TIME_NOW) != 0) {
		return xpc_retain(&_xpc_error_connection_interrupted);
	}
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	__block id reply = nil;
	xpc_connection_send_message_with_reply(connection, message,
	    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(MunchXPC result) {
		reply = (__bridge id)result;
		dispatch_semaphore_signal(pending);
		dispatch_semaphore_signal(done);
	});

	if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0) {
		return (__bridge_retained MunchXPC)reply;
	}
	static atomic_uint reported;
	if (atomic_fetch_add_explicit(&reported, 1, memory_order_relaxed) < 16) {
		dprintf(STDERR_FILENO, "munch-locationd: timed out waiting for %s\n",
		    pending == pending_self ? "the locationd synchronous service" : "a legacy CommCenter read");
	}
	return xpc_retain(&_xpc_error_connection_interrupted);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
	const void *replacement;
	const void *original;
} locationd_interpose = { locationd_sync_reply, xpc_connection_send_message_with_reply_sync };
