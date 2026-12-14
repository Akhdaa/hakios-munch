/*
 * SPDX-License-Identifier: MIT
 *
 * Ported from yfl520/hackios-raphael 56b4ec4368e3cdfc2131592796d379806f52b82d,
 * components/cellular/commcenter-cellular-release.c and commcenter-ticket-guard.h (MIT, the HakiOS authors).
 *
 * munch_cc_ticket (on; munch_cc_ticket=0 turns it off): let stock CommCenter activate Internet without Apple's
 * postponement ticket.
 *
 * Before it activates the Internet context, CommCenter (20F66, UUID 5A907E0E-BF03-376B-94E6-E737BDD40300; the
 * Redmi K20 Pro runs the same binary) asks two things of its data settings: whether activation is allowed outright,
 * and, failing that, whether Apple's postponement ticket holds it back. On a phone without Apple's baseband the
 * ticket is never granted, so the activation is postponed every time and nothing reaches the X55: "activate failed
 * ... errCode=-9" with the bridge's "start network 0". One branch is changed in a copy-on-write page of this process:
 * the first answer is taken as yes, and only the ticket check is skipped. The radio personality, SIM slot, APN and
 * WDS checks that follow stay as they are. The executable on disk is not touched.
 *
 * The change is made only when the executable's UUID and the function's first 248 bytes are those inspected.
 */
#include <libkern/OSCacheControl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

__attribute__((visibility("hidden"))) void munch_commcenter_console(const char *message);

#define CC_GUARD_ADDRESS   0x100e9b7c4ull   /* the Internet activation guard's entry, unslid */
#define CC_BRANCH_ADDRESS  0x100e9b7f4ull   /* tbnz w0, #0, 0x100e9b80c after the first vtable call */
#define CC_BRANCH_WORD     0x14000006u      /* b 0x100e9b80c: allowed, the ticket check skipped */

static const uint8_t cc_uuid[16] = {
	0x5a, 0x90, 0x7e, 0x0e, 0xbf, 0x03, 0x37, 0x6b, 0x94, 0xe6, 0xe7, 0x37, 0xbd, 0xd4, 0x03, 0x00,
};

/* the guard function as inspected: its prologue, both checks and the postponement exit */
static const uint8_t cc_guard[] = {
	0xff, 0x43, 0x01, 0xd1, 0xf8, 0x5f, 0x01, 0xa9, 0xf6, 0x57, 0x02, 0xa9, 0xf4, 0x4f, 0x03, 0xa9,
	0xfd, 0x7b, 0x04, 0xa9, 0xfd, 0x03, 0x01, 0x91, 0xf3, 0x03, 0x01, 0xaa, 0xf4, 0x03, 0x00, 0xaa,
	0x00, 0x74, 0x40, 0xf9, 0x08, 0x00, 0x40, 0xf9, 0x08, 0xbd, 0x40, 0xf9, 0x00, 0x01, 0x3f, 0xd6,
	0xc0, 0x00, 0x00, 0x37, 0x80, 0x76, 0x40, 0xf9, 0x08, 0x00, 0x40, 0xf9, 0x08, 0xd9, 0x40, 0xf9,
	0x00, 0x01, 0x3f, 0xd6, 0x80, 0x04, 0x00, 0x37, 0xf5, 0x03, 0x14, 0xaa, 0xa0, 0x8e, 0x45, 0xf8,
	0xe8, 0x03, 0x00, 0x91, 0x90, 0x9f, 0x07, 0x94, 0xe8, 0x5b, 0x40, 0xa9, 0x17, 0x25, 0x46, 0x39,
	0xf6, 0x00, 0x00, 0xb4, 0xc8, 0x22, 0x00, 0x91, 0x09, 0xfd, 0x5f, 0xc8, 0x2a, 0x05, 0x00, 0xd1,
	0x0a, 0xfd, 0x0b, 0xc8, 0xab, 0xff, 0xff, 0x35, 0x89, 0x00, 0x00, 0xb4, 0x57, 0x01, 0x00, 0x34,
	0x00, 0x00, 0x80, 0x52, 0x17, 0x00, 0x00, 0x14, 0xc8, 0x02, 0x40, 0xf9, 0x08, 0x09, 0x40, 0xf9,
	0xe0, 0x03, 0x16, 0xaa, 0x00, 0x01, 0x3f, 0xd6, 0xe0, 0x03, 0x16, 0xaa, 0x16, 0xa1, 0x07, 0x94,
	0x17, 0xff, 0xff, 0x35, 0x96, 0x76, 0x40, 0xf9, 0xe0, 0x03, 0x14, 0xaa, 0x33, 0x9e, 0x07, 0x94,
	0xe1, 0x03, 0x00, 0xaa, 0xc8, 0x02, 0x40, 0xf9, 0x08, 0xb5, 0x40, 0xf9, 0xe0, 0x03, 0x16, 0xaa,
	0x00, 0x01, 0x3f, 0xd6, 0xe0, 0x00, 0x00, 0x34, 0xe0, 0x03, 0x15, 0xaa, 0xb7, 0xc3, 0xe7, 0x97,
	0x80, 0x00, 0x00, 0x34, 0x28, 0x00, 0x80, 0x12, 0x68, 0x02, 0x00, 0xb9, 0x20, 0x00, 0x80, 0x52,
	0xfd, 0x7b, 0x44, 0xa9, 0xf4, 0x4f, 0x43, 0xa9, 0xf6, 0x57, 0x42, 0xa9, 0xf8, 0x5f, 0x41, 0xa9,
	0xff, 0x43, 0x01, 0x91, 0xc0, 0x03, 0x5f, 0xd6,
};

static bool ticket_seen;

static bool
ticket_uuid_matches(const struct mach_header_64 *h)
{
	const uint8_t *at = (const uint8_t *)(h + 1), *end = at + h->sizeofcmds;

	for (uint32_t i = 0; i < h->ncmds; i++) {
		const struct load_command *lc = (const struct load_command *)at;

		if ((size_t)(end - at) < sizeof(*lc) || lc->cmdsize < sizeof(*lc) || lc->cmdsize > (size_t)(end - at)) {
			return false;
		}
		if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
			return memcmp(((const struct uuid_command *)lc)->uuid, cc_uuid, sizeof(cc_uuid)) == 0;
		}
		at += lc->cmdsize;
	}
	return false;
}

static void
ticket_image_added(const struct mach_header *header, intptr_t slide)
{
	const struct mach_header_64 *h = (const struct mach_header_64 *)header;

	if (ticket_seen || h == NULL || h->magic != MH_MAGIC_64 || h->filetype != MH_EXECUTE || h->sizeofcmds > 65536) {
		return;
	}
	ticket_seen = true;
	if (!ticket_uuid_matches(h)) {
		munch_commcenter_console("Munch ticket: CommCenter is not 20F66's: left alone\n");
		return;
	}
	const uint8_t *guard = (const uint8_t *)(uintptr_t)(CC_GUARD_ADDRESS + (uint64_t)slide);

	if (memcmp(guard, cc_guard, sizeof(cc_guard)) != 0) {
		munch_commcenter_console("Munch ticket: the Internet guard is not as inspected: left alone\n");
		return;
	}
	uint32_t *word = (uint32_t *)(uintptr_t)(CC_BRANCH_ADDRESS + (uint64_t)slide);
	vm_address_t page = (vm_address_t)word & ~(vm_page_size - 1);

	if (vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) !=
	    KERN_SUCCESS) {
		munch_commcenter_console("Munch ticket: the code page could not be copied: left alone\n");
		return;
	}
	uint32_t original = *word;

	*word = CC_BRANCH_WORD;
	sys_icache_invalidate(word, sizeof(*word));
	if (vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) {
		*word = original;
		sys_icache_invalidate(word, sizeof(*word));
		(void)vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_EXECUTE);
		munch_commcenter_console("Munch ticket: the code page could not be made executable again: put back\n");
		return;
	}
	munch_commcenter_console("Munch ticket: Internet activation no longer waits on the postponement ticket\n");
}

__attribute__((constructor)) static void
ticket_init(void)
{
	char args[2048] = "";
	size_t size = sizeof(args) - 1;
	const char *name = getprogname();

	if (name == NULL || strcmp(name, "CommCenter") != 0) {
		return;
	}
	if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) == 0 && strstr(args, "munch_cc_ticket=0") != NULL) {
		return;
	}
	/* the executable may come before or after this library in dyld's list: the callback sees it either way */
	_dyld_register_func_for_add_image(ticket_image_added);
}
