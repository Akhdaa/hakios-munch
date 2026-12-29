
/* ---- drivers/input/fp_munch.inc (SM8250 munch extras) ---- */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wunused-variable"
/*
 * Adapted from DenialOfGravity/ios-redfin 1190-redfin-fpc-gpio.patch and
 * 1193-redfin-fpc-irq-storm-guard.patch for POCO F4 (munch, SM8250-AC,
 * goodix,fingerprint / OFILM side-mounted sensor).
 *
 * Device tree (munch) and Linux pinctrl-sm8250.c:
 *   reset = TLMM GPIO24 (SOUTH tile 0x0f500000, active-high reset polarity)
 *   irq   = TLMM GPIO23 (NORTH tile 0x0f900000, input pull-down)
 *
 * Default off (munch_fp=0 / kern.munch_fp=0): neither pin is mapped or touched
 * and nothing is logged.
 *
 * kern.munch_fp (RW int, bitmask 0..3):
 *   bit 0 (1): Goodix hardware reset on GPIO24 (low 3 ms, high 3 ms, low 10 ms,
 *              high) and configure GPIO23 as input with pull-down.
 *   bit 1 (2): enable GPIO23 rising-edge raw-status latch in TLMM INTR_CFG
 *              (+0x08) / INTR_STATUS (+0x0c) with a storm-guard counter cap.
 *              Clearing bit 1 restores GPIO23's saved INTR_CFG.
 * kern.munch_fp_irq (RO uint): count of latched/observed GPIO23 events.
 * kern.munch_fp_wait (RW int): write timeout 1..60000 ms; polls every 5 ms
 *   until GPIO23 is high or a rising edge is latched in INTR_STATUS, or times
 *   out. Reads back 1 (triggered) or 0 (timeout).
 * kern.munch_fp_state (RO string): current GPIO24/GPIO23 register snapshot.
 */
#include <kern/clock.h>
#include <kern/locks.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <sys/errno.h>
#include <sys/sysctl.h>
#include <sys/systm.h>
#include "board.h"
#include "kernel.h"




#define TLMM_NORTH_PHYS         0x0f900000UL
#define TLMM_NORTH_SIZE         0x00020000UL    /* covers GPIO 23 */
#define TLMM_SOUTH_PHYS         0x0f500000UL
#define TLMM_SOUTH_SIZE         0x00020000UL    /* covers GPIO 24 */

#define PIN_IRQ                 23U             /* TLMM NORTH */
#define PIN_RST                 24U             /* TLMM SOUTH */

#define GPIO_CFG_OFF(n)         (0x1000UL * (n))
#define GPIO_IO_OFF(n)          (0x1000UL * (n) + 0x04UL)
#define GPIO_INTR_CFG_OFF(n)    (0x1000UL * (n) + 0x08UL)
#define GPIO_INTR_ST_OFF(n)     (0x1000UL * (n) + 0x0cUL)

/* TLMM GPIO_CFG bits */
#define GPIO_PULL_DOWN          0x1U
#define GPIO_OUTPUT_ENABLE      (1U << 9)
/* TLMM GPIO_IO bits */
#define GPIO_IO_IN              (1U << 0)
#define GPIO_IO_OUT             (1U << 1)
/* TLMM INTR_CFG bits (raw status rising-edge detection, summary IRQ disabled) */
#define INTR_ENABLE             (1U << 0)
#define INTR_POL_HIGH           (1U << 1)
#define INTR_DECT_EDGE_POS      (1U << 2)
#define INTR_RAW_STATUS_EN      (1U << 4)
#define INTR_CFG_RISING_RAW     (INTR_POL_HIGH | INTR_DECT_EDGE_POS | INTR_RAW_STATUS_EN)

#define FP_MODE_RESET           (1U << 0)
#define FP_MODE_IRQ             (1U << 1)
#define FP_WAIT_POLL_MS         5U
#define FP_STORM_LIMIT          64U

static vm_offset_t tlmm_north;
static vm_offset_t tlmm_south;
static uint32_t fp_mode;
static uint32_t fp_irqs;
static uint32_t fp_storm_window;
static uint64_t fp_storm_last_ms;
static uint32_t saved_irq_intr_cfg;
static bool saved_irq_intr_valid;
static int fp_wait_result;

void darwin_fp_init(void);

static int fp_say(const char *format, ...) __printflike(1, 2);

static int
fp_say(const char *format, ...)
{
	char line[256];
	va_list list;
	int length;

	va_start(list, format);
	length = vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	for (const char *c = line; *c != 0; c++) {
		loader_log_putc(*c);
	}
	if (ml_get_interrupts_enabled()) {
		printf("%s", line);
	}
	return length;
}

static inline uint32_t
fp_rd(vm_offset_t base, vm_offset_t off)
{
	return *(volatile uint32_t *)(base + off);
}

static inline void
fp_wr(vm_offset_t base, vm_offset_t off, uint32_t value)
{
	*(volatile uint32_t *)(base + off) = value;
}

static uint64_t
fp_now_ms(void)
{
	uint64_t ns = 0;

	absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
	return ns / NSEC_PER_MSEC;
}

static void
fp_sleep_ms(uint32_t ms)
{
	delay_for_interval(ms, NSEC_PER_MSEC);
}

static bool
fp_map_tiles(void)
{
	if (tlmm_north == 0) {
		tlmm_north = ml_io_map(TLMM_NORTH_PHYS, TLMM_NORTH_SIZE);
	}
	if (tlmm_south == 0) {
		tlmm_south = ml_io_map(TLMM_SOUTH_PHYS, TLMM_SOUTH_SIZE);
	}
	if (tlmm_north == 0 || tlmm_south == 0) {
		fp_say("munch-fp: failed to map TLMM tiles (north=%#lx south=%#lx)\n",
		    (unsigned long)tlmm_north, (unsigned long)tlmm_south);
		return false;
	}
	return true;
}

static void
fp_note_irq(void)
{
	uint64_t now = fp_now_ms();

	if (now - fp_storm_last_ms > 1000) {
		fp_storm_window = 0;
		fp_storm_last_ms = now;
	}
	fp_irqs++;
	fp_storm_window++;
	if (fp_storm_window > FP_STORM_LIMIT && (fp_mode & FP_MODE_IRQ)) {
		if (saved_irq_intr_valid) {
			fp_wr(tlmm_north, GPIO_INTR_CFG_OFF(PIN_IRQ), saved_irq_intr_cfg);
			saved_irq_intr_valid = false;
		}
		fp_mode &= ~FP_MODE_IRQ;
		fp_say("munch-fp: IRQ storm guard tripped (%u events/s), disabling latch\n",
		    fp_storm_window);
	}
}

static void
fp_hw_reset(void)
{
	/* Configure IRQ pin as input with pull-down before toggling reset. */
	fp_wr(tlmm_north, GPIO_CFG_OFF(PIN_IRQ), GPIO_PULL_DOWN);

	/* Goodix reset sequence on active-high GPIO24 (SOUTH). */
	fp_wr(tlmm_south, GPIO_IO_OFF(PIN_RST), 0);
	fp_wr(tlmm_south, GPIO_CFG_OFF(PIN_RST), GPIO_OUTPUT_ENABLE);
	fp_sleep_ms(3);
	fp_wr(tlmm_south, GPIO_IO_OFF(PIN_RST), GPIO_IO_OUT);
	fp_sleep_ms(3);
	fp_wr(tlmm_south, GPIO_IO_OFF(PIN_RST), 0);
	fp_sleep_ms(10);
	fp_wr(tlmm_south, GPIO_IO_OFF(PIN_RST), GPIO_IO_OUT);
	fp_sleep_ms(5);

	uint32_t irq_level = fp_rd(tlmm_north, GPIO_IO_OFF(PIN_IRQ)) & GPIO_IO_IN;
	fp_say("munch-fp: reset done irq=%u\n", irq_level);
}

static void
fp_set_mode(uint32_t req)
{
	uint32_t new_mode = req & (FP_MODE_RESET | FP_MODE_IRQ);

	if (new_mode == 0) {
		if (saved_irq_intr_valid && tlmm_north != 0) {
			fp_wr(tlmm_north, GPIO_INTR_CFG_OFF(PIN_IRQ), saved_irq_intr_cfg);
			saved_irq_intr_valid = false;
		}
		fp_mode = 0;
		return;
	}
	if (!fp_map_tiles()) {
		return;
	}
	if (new_mode & FP_MODE_RESET) {
		fp_hw_reset();
	}
	if ((new_mode & FP_MODE_IRQ) && !(fp_mode & FP_MODE_IRQ)) {
		saved_irq_intr_cfg = fp_rd(tlmm_north, GPIO_INTR_CFG_OFF(PIN_IRQ));
		saved_irq_intr_valid = true;
		fp_wr(tlmm_north, GPIO_INTR_CFG_OFF(PIN_IRQ), INTR_CFG_RISING_RAW);
		fp_wr(tlmm_north, GPIO_INTR_ST_OFF(PIN_IRQ), 0);
		fp_storm_window = 0;
		fp_storm_last_ms = fp_now_ms();
	} else if (!(new_mode & FP_MODE_IRQ) && (fp_mode & FP_MODE_IRQ)) {
		if (saved_irq_intr_valid) {
			fp_wr(tlmm_north, GPIO_INTR_CFG_OFF(PIN_IRQ), saved_irq_intr_cfg);
			saved_irq_intr_valid = false;
		}
	}
	fp_mode = new_mode;
}

static int
munch_fp_mode_sysctl SYSCTL_HANDLER_ARGS
{
#pragma unused(arg1, arg2)
	int val = (int)fp_mode;
	int err = sysctl_handle_int(oidp, &val, 0, req);

	if (err == 0 && req->newptr != USER_ADDR_NULL) {
		if (val < 0 || val > 3) {
			return EINVAL;
		}
		fp_set_mode((uint32_t)val);
	}
	return err;
}

static int
munch_fp_wait_sysctl SYSCTL_HANDLER_ARGS
{
#pragma unused(arg1, arg2)
	int val = fp_wait_result;
	int err = sysctl_handle_int(oidp, &val, 0, req);

	if (err != 0 || req->newptr == USER_ADDR_NULL) {
		return err;
	}
	if (val < 1 || val > 60000) {
		return EINVAL;
	}
	if (!fp_map_tiles()) {
		fp_wait_result = 0;
		return ENXIO;
	}
	uint64_t end_ms = fp_now_ms() + (uint64_t)val;
	fp_wait_result = 0;
	for (;;) {
		uint32_t in_level = fp_rd(tlmm_north, GPIO_IO_OFF(PIN_IRQ)) & GPIO_IO_IN;
		uint32_t st = fp_rd(tlmm_north, GPIO_INTR_ST_OFF(PIN_IRQ)) & 1U;
		if (in_level != 0 || st != 0) {
			if (st != 0) {
				fp_wr(tlmm_north, GPIO_INTR_ST_OFF(PIN_IRQ), 0);
			}
			fp_note_irq();
			fp_wait_result = 1;
			break;
		}
		if (fp_now_ms() >= end_ms) {
			break;
		}
		fp_sleep_ms(FP_WAIT_POLL_MS);
	}
	return 0;
}

static int
munch_fp_state_sysctl SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
	char buf[160];

	if (tlmm_north == 0 || tlmm_south == 0) {
		snprintf(buf, sizeof(buf), "rst=gpio24 irq=gpio23 unmapped irqs=%u mode=%u", fp_irqs, fp_mode);
	} else {
		uint32_t rst_cfg = fp_rd(tlmm_south, GPIO_CFG_OFF(PIN_RST));
		uint32_t rst_io = fp_rd(tlmm_south, GPIO_IO_OFF(PIN_RST));
		uint32_t irq_cfg = fp_rd(tlmm_north, GPIO_CFG_OFF(PIN_IRQ));
		uint32_t irq_io = fp_rd(tlmm_north, GPIO_IO_OFF(PIN_IRQ));
		uint32_t irq_intr = fp_rd(tlmm_north, GPIO_INTR_CFG_OFF(PIN_IRQ));
		uint32_t irq_st = fp_rd(tlmm_north, GPIO_INTR_ST_OFF(PIN_IRQ)) & 1U;

		snprintf(buf, sizeof(buf),
		    "rst=gpio24 out=%u oe=%u cfg=%#x irq=gpio23 in=%u cfg=%#x intr=%#x st=%u irqs=%u mode=%u",
		    (rst_io & GPIO_IO_OUT) ? 1U : 0U,
		    (rst_cfg & GPIO_OUTPUT_ENABLE) ? 1U : 0U,
		    rst_cfg,
		    irq_io & GPIO_IO_IN,
		    irq_cfg,
		    irq_intr,
		    irq_st,
		    fp_irqs,
		    fp_mode);
	}
	return SYSCTL_OUT(req, buf, strlen(buf) + 1);
}

SYSCTL_PROC(_kern, OID_AUTO, munch_fp, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED,
    NULL, 0, munch_fp_mode_sysctl, "I", "Goodix FP GPIO control (0 off, 1 reset, 2 IRQ latch, 3 both)");
SYSCTL_UINT(_kern, OID_AUTO, munch_fp_irq, CTLFLAG_RD | CTLFLAG_LOCKED,
    &fp_irqs, 0, "Goodix FP GPIO23 event count");
SYSCTL_PROC(_kern, OID_AUTO, munch_fp_wait, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED,
    NULL, 0, munch_fp_wait_sysctl, "I", "Wait N ms (1..60000) for Goodix FP GPIO23 high or latched edge");
SYSCTL_PROC(_kern, OID_AUTO, munch_fp_state, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    NULL, 0, munch_fp_state_sysctl, "A", "Goodix FP GPIO24/GPIO23 TLMM state");

void
darwin_fp_init(void)
{
	if (!darwin_board_has(DARWIN_HAS_EXTRAS_SM8250)) {
		return;
	}
	uint32_t asked = 0;

	if (!PE_parse_boot_argn("munch_fp", &asked, sizeof(asked)) || asked == 0) {
		return;
	}
	fp_set_mode(asked & (FP_MODE_RESET | FP_MODE_IRQ));
}

void
darwin_fp_quiesce(void)
{
}

#pragma clang diagnostic pop
