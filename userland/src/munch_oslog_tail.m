/*
 * munch_oslog_tail: the os_log of a few named programs on the console, for programs launchd does not start from a job
 * of ours (applications such as Safari and their XPC services), whose os_log OSLOG= cannot reach.
 *
 * It asks logd for its live stream (LoggingSupport's OSLogEventLiveStore / OSLogEventLiveStream, private, iOS 16.5:
 * the entitlement com.apple.private.logging.stream), keeps the events whose program is named, and writes each as one
 * line "oslog[NAME PID] SUBSYSTEM: MESSAGE" to /dev/console. At most munch_oslog_rate= lines a second (default 40; the
 * rest are counted and said once a second), so a chatty program cannot flood the console as MUNCH_ABM_LOG_ALL=1's
 * WirelessRadioManagerd did in run27 (about 90 lines a second).
 *
 * munch_oslog_procs=NAME,NAME  the programs, by executable name (default: MobileSafari and WebKit's three services,
 *                              and mediaplaybackd; mediaserverd only when named: run28 had it at 200+ lines a
 *                              second, mostly RunningBoard's state updates). munch_oslog=0 turns it off.
 * RunningBoard's own lines ("Received state update", observedProcessStatesDidChange) are left out whoever says them.
 * munch_oslog_rate=N           lines a second at most (1-500, default 40).
 */
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

@interface OSLogEventLiveStore : NSObject
+ (instancetype)liveLocalStore;
- (void)prepareWithCompletionHandler:(void (^)(id source, NSError *error))handler;
@end

@interface OSLogEventLiveStream : NSObject
- (instancetype)initWithLiveSource:(id)source;
- (void)setEventHandler:(void (^)(id event))handler;
- (void)setFilterPredicate:(NSPredicate *)predicate;
- (void)setInvalidationHandler:(void (^)(int reason, id info))handler;
- (void)setDroppedEventHandler:(void (^)(id dropped))handler;
- (void)activate;
@end

#define DEFAULT_PROCS "MobileSafari,com.apple.WebKit.WebContent,com.apple.WebKit.GPU,com.apple.WebKit.Networking," \
                      "mediaplaybackd"

static int console = -1;
static _Atomic unsigned sent_this_second, dropped_this_second;
static unsigned rate = 40;

static void
say(const char *line)
{
	size_t n = strlen(line);

	if (console < 0) {
		console = open("/dev/console", O_WRONLY | O_NOCTTY | O_CLOEXEC);
	}
	(void)write(console >= 0 ? console : STDERR_FILENO, line, n);
}

static const char *
boot_arg(const char *args, const char *name, char *value, size_t size)
{
	size_t length = strlen(name);
	const char *p = args, *found = NULL;

	while (*(p += strspn(p, " \t")) != '\0') {
		size_t word = strcspn(p, " \t");

		if (word > length && p[length] == '=' && strncmp(p, name, length) == 0) {
			found = p + length + 1;
		}
		p += word;
	}
	if (found == NULL) {
		return NULL;
	}
	size_t word = strcspn(found, " \t");

	if (word > size - 1) {
		word = size - 1;
	}
	memcpy(value, found, word);
	value[word] = '\0';
	return value;
}

static id
event_value(id event, NSString *key)
{
	@try {
		return [event valueForKey:key];
	} @catch (NSException *e) {
		return nil;
	}
}

int
main(void)
{
	@autoreleasepool {
		char args[1024] = "", value[512] = "";
		size_t size = sizeof(args) - 1;

		(void)sysctlbyname("kern.bootargs", args, &size, NULL, 0);
		if (boot_arg(args, "munch_oslog", value, sizeof(value)) != NULL && strcmp(value, "0") == 0) {
			return 0;
		}
		if (boot_arg(args, "munch_oslog_rate", value, sizeof(value)) != NULL) {
			long r = strtol(value, NULL, 10);

			rate = r >= 1 && r <= 500 ? (unsigned)r : rate;
		}
		NSString *list = boot_arg(args, "munch_oslog_procs", value, sizeof(value)) != NULL ?
		    [NSString stringWithUTF8String:value] : @DEFAULT_PROCS;
		NSSet<NSString *> *wanted = [NSSet setWithArray:[list componentsSeparatedByString:@","]];
		Class store_class = NSClassFromString(@"OSLogEventLiveStore");
		Class stream_class = NSClassFromString(@"OSLogEventLiveStream");

		if (store_class == Nil || stream_class == Nil) {
			[[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/LoggingSupport.framework"] load];
			store_class = NSClassFromString(@"OSLogEventLiveStore");
			stream_class = NSClassFromString(@"OSLogEventLiveStream");
		}
		if (store_class == Nil || stream_class == Nil) {
			say("munch_oslog_tail: LoggingSupport has no live stream here: nothing forwarded\n");
			return 1;
		}
		char line[300];

		snprintf(line, sizeof(line), "munch_oslog_tail: forwarding the os_log of %s (at most %u lines a second)\n",
		    list.UTF8String, rate);
		say(line);

		/* once a second: the count of lines held back, and a fresh allowance */
		dispatch_source_t tick = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
		    dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
		dispatch_source_set_timer(tick, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
		dispatch_source_set_event_handler(tick, ^{
			unsigned held = atomic_exchange(&dropped_this_second, 0);

			atomic_store(&sent_this_second, 0);
			if (held != 0) {
				char note[120];

				snprintf(note, sizeof(note), "munch_oslog_tail: %u lines held back in the last second (munch_oslog_rate=%u)\n",
				    held, rate);
				say(note);
			}
		});
		dispatch_resume(tick);

		OSLogEventLiveStore *store = [store_class liveLocalStore];
		static OSLogEventLiveStream *stream;

		[store prepareWithCompletionHandler:^(id source, NSError *error) {
			if (source == nil) {
				char why[300];

				snprintf(why, sizeof(why), "munch_oslog_tail: logd's live store refused: %s\n",
				    error.description.UTF8String ?: "?");
				say(why);
				exit(1);
			}
			stream = [[stream_class alloc] initWithLiveSource:source];
			[stream setEventHandler:^(id event) {
				NSString *path = event_value(event, @"processImagePath");
				NSString *name = path.lastPathComponent;

				if (name == nil || ![wanted containsObject:name]) {
					return;
				}
				NSString *message = event_value(event, @"composedMessage") ?: @"";
				NSString *subsystem = event_value(event, @"subsystem") ?: @"";

				if ([subsystem isEqualToString:@"com.apple.runningboard"] ||
				    [message hasPrefix:@"observedProcessStatesDidChange"]) {
					return;
				}
				if (atomic_fetch_add(&sent_this_second, 1) >= rate) {
					atomic_fetch_add(&dropped_this_second, 1);
					return;
				}
				NSNumber *pid = event_value(event, @"processIdentifier");
				char out[1024];

				snprintf(out, sizeof(out), "oslog[%s %d] %s: %s\n", name.UTF8String, pid.intValue,
				    subsystem.UTF8String ?: "", [message stringByReplacingOccurrencesOfString:@"\n"
				    withString:@" "].UTF8String ?: "");
				say(out);
			}];
			[stream setInvalidationHandler:^(int reason, id info) {
				char why[120];

				(void)info;
				snprintf(why, sizeof(why), "munch_oslog_tail: logd ended the stream (reason %d); launchd starts it again\n",
				    reason);
				say(why);
				exit(2);
			}];
			[stream activate];
		}];
		dispatch_main();
	}
}
