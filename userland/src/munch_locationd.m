/* Keep synchronous legacy radio reads and locationd self-queries bounded. */
#include <dispatch/dispatch.h>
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

__attribute__((constructor)) static void
enable_locationd_timeout(void)
{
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
		pending = pending_self;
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
