/*
 * SPDX-License-Identifier: MIT
 *
 * munch_cc_actrace=1 (off): where stock CommCenter's data activation gives up.
 *
 * On munch (run23..run29) every internet activation ends in "activate failed ... errCode=-9" (kAppTemporaryFailure):
 * the QMI data context refuses at once, sends nothing to the X55 (the bridge counts "start network 0") and says no
 * reason. CommCenter (iOS 16.5, 20F66) has no symbols there, so this finds the refusal from the outside: a BRK at the
 * entry of two of its functions, and on each hit the call chain (frame pointers), the first argument registers and
 * the return address, as image-relative addresses -- nothing else of the process. The original instruction is put
 * back at once and CommCenter goes on as before; the BRK is put back 20 s later, at most ACTRACE_HITS times each.
 *
 *   handleDataContextActivateError_Sync  0x100b32b6c  the data settings' error path: its callers name the refusal
 *   QMI context initiateBackoff          0x100de64ac  the QMI context's retry timer after a refused activation
 *
 * The addresses are those of 20F66's CommCenter (unslid); the entry instructions are checked before anything is
 * written, so another build of CommCenter is left alone.
 */
#include <dlfcn.h>
#include <libkern/OSCacheControl.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

__attribute__((visibility("hidden"))) void munch_commcenter_console(const char *message);

#define ACTRACE_HITS    6
#define ACTRACE_FRAMES  14
#define BRK_INSN        0xd4200000u    /* brk #0 */

static struct actrace_point {
	const char *name;
	uint64_t va;            /* 20F66 CommCenter, unslid */
	uint32_t expect;        /* its first instruction */
	uint32_t *at;
	unsigned hits;
	volatile bool armed;
} points[] = {
	{ "handleDataContextActivateError_Sync", 0x100b32b6cull, 0xd10543ffu, NULL, 0, false },  /* sub sp, sp, #0x150 */
	{ "QMIContext initiateBackoff",          0x100de64acull, 0xd10343ffu, NULL, 0, false },  /* sub sp, sp, #0xd0 */
};
#define NPOINTS (sizeof(points) / sizeof(points[0]))

static intptr_t cc_slide;

static bool
write_insn(uint32_t *at, uint32_t insn)
{
	vm_address_t page = (vm_address_t)at & ~(vm_page_size - 1);

	if (vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) !=
	    KERN_SUCCESS) {
		return false;
	}
	*at = insn;
	sys_icache_invalidate(at, sizeof(*at));
	return vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_EXECUTE) == KERN_SUCCESS;
}

/* "cc+0x100b3198c" for CommCenter's own code, "libfoo+0x1234" for any other image, the raw value otherwise */
static int
name_address(char *out, size_t size, uintptr_t address)
{
	Dl_info info;

	if (dladdr((void *)address, &info) != 0 && info.dli_fbase != NULL && info.dli_fname != NULL) {
		const char *image = strrchr(info.dli_fname, '/');

		image = image ? image + 1 : info.dli_fname;
		if (strcmp(image, "CommCenter") == 0) {
			return snprintf(out, size, " %llx", (unsigned long long)(address - cc_slide));
		}
		return snprintf(out, size, " %s+%lx", image, (unsigned long)(address - (uintptr_t)info.dli_fbase));
	}
	return snprintf(out, size, " ?%lx", (unsigned long)address);
}

static void
actrace_trap(int sig, siginfo_t *info, void *opaque)
{
	ucontext_t *ctx = opaque;
	uintptr_t pc = (uintptr_t)ctx->uc_mcontext->__ss.__pc;
	struct actrace_point *p = NULL;

	(void)info;
	for (unsigned i = 0; i < NPOINTS; i++) {
		if (points[i].at != NULL && (uintptr_t)points[i].at == pc) {
			p = &points[i];
		}
	}
	if (p == NULL) {
		/* not ours: as if no handler were here */
		signal(sig, SIG_DFL);
		return;
	}
	/* put the instruction back first: CommCenter resumes on it */
	(void)write_insn(p->at, p->expect);
	p->armed = false;
	p->hits++;

	char line[900];
	int used = snprintf(line, sizeof(line), "Munch actrace: %s hit %u: x0 %llx x1 %llx x2 %llx x3 %llx; lr", p->name,
	    p->hits, (unsigned long long)ctx->uc_mcontext->__ss.__x[0], (unsigned long long)ctx->uc_mcontext->__ss.__x[1],
	    (unsigned long long)ctx->uc_mcontext->__ss.__x[2], (unsigned long long)ctx->uc_mcontext->__ss.__x[3]);
	used += name_address(line + used, sizeof(line) - (size_t)used, (uintptr_t)ctx->uc_mcontext->__ss.__lr);
	used += snprintf(line + used, sizeof(line) - (size_t)used, "; frames");

	/* the frame records: [fp] the caller's fp, [fp + 8] its return address (the thread's own stack) */
	uintptr_t fp = (uintptr_t)ctx->uc_mcontext->__ss.__fp;

	for (unsigned i = 0; i < ACTRACE_FRAMES && fp != 0 && (fp & 7) == 0 && used > 0 && (size_t)used < sizeof(line) - 40;
	    i++) {
		uintptr_t next = ((uintptr_t *)fp)[0], ret = ((uintptr_t *)fp)[1] & 0x0000000fffffffffull;

		if (ret == 0) {
			break;
		}
		used += name_address(line + used, sizeof(line) - (size_t)used, ret);
		if (next <= fp) {
			break;
		}
		fp = next;
	}
	if (used > 0 && (size_t)used < sizeof(line) - 2) {
		line[used++] = '\n';
		line[used] = 0;
	}
	munch_commcenter_console(line);
}

static void *
actrace_rearm(void *unused)
{
	(void)unused;
	for (;;) {
		sleep(20);
		bool any = false;

		for (unsigned i = 0; i < NPOINTS; i++) {
			struct actrace_point *p = &points[i];

			if (p->at != NULL && !p->armed && p->hits < ACTRACE_HITS) {
				p->armed = write_insn(p->at, BRK_INSN);
			}
			any |= p->at != NULL && p->hits < ACTRACE_HITS;
		}
		if (!any) {
			munch_commcenter_console("Munch actrace: every point has had its hits; done\n");
			return NULL;
		}
	}
}

__attribute__((constructor)) static void
actrace_init(void)
{
	char args[2048] = "";
	size_t size = sizeof(args) - 1;
	const char *name = getprogname();

	if (name == NULL || strcmp(name, "CommCenter") != 0) {
		return;
	}
	if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) != 0 || strstr(args, "munch_cc_actrace=1") == NULL) {
		return;
	}
	cc_slide = _dyld_get_image_vmaddr_slide(0);

	struct sigaction sa;

	memset(&sa, 0, sizeof(sa));
	sa.sa_sigaction = actrace_trap;
	sa.sa_flags = SA_SIGINFO | SA_NODEFER;
	sigemptyset(&sa.sa_mask);
	if (sigaction(SIGTRAP, &sa, NULL) != 0) {
		munch_commcenter_console("Munch actrace: no SIGTRAP handler; off\n");
		return;
	}
	char line[200];

	for (unsigned i = 0; i < NPOINTS; i++) {
		struct actrace_point *p = &points[i];
		uint32_t *at = (uint32_t *)(uintptr_t)(p->va + (uint64_t)cc_slide);

		if (*at != p->expect) {
			snprintf(line, sizeof(line), "Munch actrace: %s: entry %08x, not %08x (another CommCenter): left alone\n",
			    p->name, *at, p->expect);
			munch_commcenter_console(line);
			continue;
		}
		p->at = at;
		p->armed = write_insn(at, BRK_INSN);
		snprintf(line, sizeof(line), "Munch actrace: %s at %llx %s\n", p->name, (unsigned long long)p->va,
		    p->armed ? "armed" : "NOT armed (code page not writable)");
		munch_commcenter_console(line);
	}

	pthread_t thread;

	if (pthread_create(&thread, NULL, actrace_rearm, NULL) == 0) {
		pthread_detach(thread);
	}
}
