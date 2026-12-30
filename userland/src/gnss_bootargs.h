/* GNSS boot-argument defaults follow xiongnemo/hakios-alioth (b0b440c). */
#ifndef HAKIOS_GNSS_BOOTARGS_H
#define HAKIOS_GNSS_BOOTARGS_H

#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/sysctl.h>

static inline unsigned
boot_arg_number_default(const char *args, const char *key, unsigned otherwise)
{
	size_t length = strlen(key);
	unsigned result = otherwise;

	for (const char *p = args; (p = strstr(p, key)) != NULL; p += length) {
		if (p != args && !isspace((unsigned char)p[-1])) {
			continue;
		}
		const char *value = p + length;
		char *end;
		if (*value < '0' || *value > '9') {
			continue;
		}
		errno = 0;
		unsigned long n = strtoul(value, &end, 10);
		if (errno == 0 && n <= UINT_MAX && (*end == 0 || isspace((unsigned char)*end))) {
			result = (unsigned)n;
		}
	}
	return result;
}

static inline unsigned
boot_arg_number(const char *args, const char *key)
{
	return boot_arg_number_default(args, key, 0);
}

/*
 * munch_cell=1 is a profile the kernel expands (pexpert/gen/bootargs.c, munch_cell_profile). kern.bootargs
 * carries that profile only while the line has room, and its GNSS arguments come last, so on a full line
 * (1023 characters) user space does not see them although the kernel runs the modem's GNSS. These are
 * their profile values; an argument the line gives keeps the line's value.
 */
static inline unsigned
munch_cell_number(const char *args, const char *key)
{
	static const char profile[] = "munch_modem_loc=1 munch_modem_assist=1 gnss_seed_auth=30";
	unsigned otherwise = boot_arg_number(args, "munch_cell=") == 1 ? boot_arg_number(profile, key) : 0;

	return boot_arg_number_default(args, key, otherwise);
}

/* Location Services preferences: a volatile /private/var, or the DSU keep-data volume
 * (ported from SunuWijaya/hakios-xiaomi-munch 516d4747).
 */
static inline int
gnss_ram_var(const char *args)
{
	struct statfs fs;

	return boot_arg_number(args, "var_store=") == 0 && statfs("/private/var", &fs) == 0 &&
	       (strcmp(fs.f_fstypename, "ramfs") == 0 ||
		(boot_arg_number(args, "dsu_data=") == 1 && strcmp(fs.f_fstypename, "hfs") == 0));
}

#endif
