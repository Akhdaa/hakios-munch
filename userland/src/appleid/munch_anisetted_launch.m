/* munch: from buhuo666/xiaomi-pad5-nabu-ipad-os userland/common-mainline/nabu_anisetted_launch.m (MIT, (c) 2026 buhuo666 and project contributors; see src/appleid/LICENSE.nabu). */
/* SPDX-License-Identifier: MIT
 * Boot-time launcher for /redwood/sbin/munch_anisetted.
 * Ensures /private/var/nabu_auth and /private/var/nabu_auth/adi exist with
 * proper permissions and execs munch_anisetted without overwriting state.json
 * with iOS AADeviceInfo.udid (which would clobber the 36-char UUID munch_id
 * boot-arg and cause GSA -29004 environment mismatch).
 */
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    (void)mkdir("/private/var/nabu_auth", 0755);
    (void)chmod("/private/var/nabu_auth", 0755);
    (void)mkdir("/private/var/nabu_auth/adi", 0700);
    (void)chmod("/private/var/nabu_auth/adi", 0700);
    fprintf(stderr, "[munch_anisetted_launch] exec /redwood/sbin/munch_anisetted\n");
    fflush(stderr);
    char *const execArgv[] = {
        (char *)"/redwood/sbin/munch_anisetted",
        (char *)"--state-dir",
        (char *)"/private/var/nabu_auth/adi",
        NULL
    };
    execv(execArgv[0], execArgv);
    perror("[munch_anisetted_launch] execv /redwood/sbin/munch_anisetted failed");
    return 127;
}
