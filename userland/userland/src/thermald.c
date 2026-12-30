/*
 * thermald: the phone's heat, as Darwin hears about it.
 *
 * The kernel's thermal service (drivers/power/thermal.c) reads the SoC's
 * sensors, slows the cores when they get hot, and keeps a pressure level in kern.darwin.thermal_pressure:
 * Darwin's own scale, 0 nominal, 1 moderate, 2 heavy, 3 trapping, 4 sleeping. On an iPhone it is
 * thermalmonitord that says how hot the phone is; here nobody would, so apps would never hear of it --
 * ProcessInfo.thermalState would stay "nominal" while the cores are being slowed down. This daemon
 * passes the level on the way Darwin passes it: as the state of the Darwin notification
 * com.apple.system.thermalpressurelevel (OSThermalNotification.h, which ProcessInfo reads), posted
 * whenever it changes.
 *
 *   thermald            stay, and pass the level on (the job com.darwin.thermald does this)
 *   thermald show       the kernel's table: every sensor, every group of cores (kern.darwin.thermal)
 *   thermald level      the level now, as a number and a word
 *
 * Without the kernel's service (QEMU, thermal=0) it says so once and ends.
 */
#include <errno.h>
#include <fcntl.h>
#include <notify.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define PRESSURE_NAME   "com.apple.system.thermalpressurelevel"
#define POLL_US         1000000                 /* the kernel decides every 250 ms; apps need not hear faster */

static const char *const level_names[] = { "nominal", "moderate", "heavy", "trapping", "sleeping" };

/* the kernel's level now; -1 when there is no thermal service */
static int
kernel_level(void)
{
	int level = -1, running = 0;
	size_t len = sizeof(running);

	if (sysctlbyname("kern.darwin.thermal_running", &running, &len, NULL, 0) == 0 && running) {
		len = sizeof(level);
		if (sysctlbyname("kern.darwin.thermal_pressure", &level, &len, NULL, 0) == 0) {
			return level;
		}
	}
	len = sizeof(running);
	if (sysctlbyname("hw.thermal.running", &running, &len, NULL, 0) == 0 && running) {
		len = sizeof(level);
		if (sysctlbyname("hw.thermal.pressure", &level, &len, NULL, 0) == 0) {
			return level;
		}
	}
	return -1;
}

static int
show(void)
{
	static char text[4096];
	size_t len = sizeof(text);
	int hottest = 0, pressure = 0, trip = 0, clear = 0, critical = 0;
	unsigned int step = 0, most = 0;

	if (sysctlbyname("kern.darwin.thermal", text, &len, NULL, 0) == 0) {
		fputs(text, stdout);
		return 0;
	}
	len = sizeof(hottest);
	if (sysctlbyname("hw.thermal.hottest", &hottest, &len, NULL, 0) != 0) {
		printf("thermald: this kernel has no thermal service\n");
		return 1;
	}
	len = sizeof(step); (void)sysctlbyname("hw.thermal.step", &step, &len, NULL, 0);
	len = sizeof(most); (void)sysctlbyname("hw.thermal.most", &most, &len, NULL, 0);
	len = sizeof(pressure); (void)sysctlbyname("hw.thermal.pressure", &pressure, &len, NULL, 0);
	len = sizeof(trip); (void)sysctlbyname("hw.thermal.trip", &trip, &len, NULL, 0);
	len = sizeof(clear); (void)sysctlbyname("hw.thermal.clear", &clear, &len, NULL, 0);
	len = sizeof(critical); (void)sysctlbyname("hw.thermal.critical", &critical, &len, NULL, 0);
	printf("hottest=%d.%dC step=%u/%u pressure=%d (%s) trip=%d.%dC clear=%d.%dC critical=%d.%dC\n",
	    hottest / 10, hottest < 0 ? -(hottest % 10) : hottest % 10, step, most, pressure,
	    pressure >= 0 && pressure <= 4 ? level_names[pressure] : "?",
	    trip / 10, trip % 10, clear / 10, clear % 10, critical / 10, critical % 10);
	return 0;
}

/* tell Darwin: the level as the notification's state, then the notification itself */
static void
post(int token, int level)
{
	uint32_t status = notify_set_state(token, (uint64_t)level);

	if (status != NOTIFY_STATUS_OK) {
		printf("thermald: notify_set_state: %u\n", status);
	}
	status = notify_post(PRESSURE_NAME);
	if (status != NOTIFY_STATUS_OK) {
		printf("thermald: notify_post: %u\n", status);
	}
}

static int
serve(void)
{
	int token, last = -1, level = kernel_level();
	int lockfd;

	if (level < 0) {
		printf("thermald: no thermal service in this kernel (thermal=0, or not a phone): nothing to pass on\n");
		return 0;
	}
	lockfd = open("/var/run/thermald.lock", O_CREAT | O_RDWR, 0644);
	if (lockfd >= 0 && flock(lockfd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK) {
		close(lockfd);
		return 0;
	}
	if (notify_register_check(PRESSURE_NAME, &token) != NOTIFY_STATUS_OK) {
		printf("thermald: cannot register %s\n", PRESSURE_NAME);
		return 1;
	}
	printf("thermald: passing the kernel's thermal pressure to Darwin (%s)\n", PRESSURE_NAME);
	for (;;) {
		level = kernel_level();
		if (level >= 0 && level != last) {
			post(token, level);
			printf("thermald: pressure %s (%d)%s\n", level <= 4 ? level_names[level] : "?", level,
			    level >= 2 ? ": the cores are being slowed down" : "");
			fflush(stdout);
			last = level;
		}
		usleep(POLL_US);
	}
}

int
main(int argc, char **argv)
{
	if (argc > 1 && strcmp(argv[1], "show") == 0) {
		return show();
	}
	if (argc > 1 && strcmp(argv[1], "level") == 0) {
		int level = kernel_level();
		printf("%d %s\n", level, level >= 0 && level <= 4 ? level_names[level] : "no thermal service");
		return level < 0;
	}
	return serve();
}
