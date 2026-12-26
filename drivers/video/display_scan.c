/*
 * What the firmware left the display controller doing, read from its registers: where the panel's refresh is at this moment, for the display's
 * driver (drivers/iokit/MiniIOMobileFramebuffer.cpp, boot-arg fb_scan), and a look at all of it for a person (display_probe=1).
 *
 * Where the clocks and the panel's interface are is the SoC file's clocks { } and display { }. Nothing here is the GPU's.
 *
 *   display_probe=1    while the system starts: read the panel's timing, its counters and who reads the framebuffer (probe() below). Two
 *                      clocks are turned on, nothing else is written; every access is announced and waited for
 *   display_clocks=1   three registers that say whether the display's clocks are on. Nothing is written
 */
#include <kern/clock.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <pexpert/pexpert.h>
#include <sys/systm.h>
#include <sys/board/display.h>
#include <sys/board/drivers.h>
#include "board.h"
#include "kernel.h"
#include "log.h"
#include "option.h"
#include "time.h"
#define DARWIN_MMIO_EXACT
#include "mmio.h"
#include "qcom_cc.h"
#include "cmd_db.h"
#include "rpmh.h"

static bool quiet;                      /* repeating accesses that have been announced and seen to work: say nothing */

DARWIN_DEFINE_SAY(true)
#define printf say

#define BRINGUP_OF              "display"
#define BRINGUP_SILENT          quiet
#define BRINGUP_WATCH(what, physical)   darwin_mmio_watch((what), (physical))
#define BRINGUP_WATCHED()               darwin_mmio_watch(NULL, 0)
#include "bringup.h"                    /* registers read and written aloud */

/* ---- where it is --------------------------------------------------------------------------------------- */

static struct block gcc = { "gcc", 0, 0x200000 };                       /* soc: clocks { } gcc */
static struct block dispcc = { "dispcc", 0, 0x4000 };                   /* soc: clocks { } dispcc */
static struct block disp_intf;                                          /* the interface the panel hangs on */
#define GCC_DISP_AHB_CBCR       (darwin_board()->clocks.gcc_disp_ahb_cbcr)      /* gcc_disp_ahb_clk */
/*
 * Where the clocks and the panel's interface are differs between SoCs (on shima the DSI interfaces are
 * intf1 and intf2 at 0x6b800 and 0x6c000 in the display block; yupik has its one elsewhere), so it is
 * the board's data: its soc.dtsi, clocks { } and display { } intf1.
 */
struct display_layout {
	uint32_t core_gdscr, pclk0_cbcr, mdp_cbcr, ahb_cbcr;
	uint32_t intf_page, intf_at;                    /* the interface's page, and its registers within it */
};
/* the board's (board/board.h: clocks { } and display { } of its SoC's file), once display_layout_known() has said yes */
static struct display_layout display_of_board;
static const struct display_layout *display = &display_of_board;

static bool
display_layout_known(void)
{
	const struct darwin_board *board = darwin_board();

	if (board == NULL || board->display.intf == 0 || board->clocks.dispcc == 0) {
		return false;
	}
	gcc.phys = board->clocks.gcc;
	dispcc.phys = board->clocks.dispcc;
	display_of_board = (struct display_layout){
		.core_gdscr = board->clocks.dispcc_mdss_gdscr, .pclk0_cbcr = board->clocks.dispcc_mdss_pclk0_cbcr,
		.mdp_cbcr = board->clocks.dispcc_mdss_mdp_cbcr, .ahb_cbcr = board->clocks.dispcc_mdss_ahb_cbcr,
		.intf_page = board->display.intf & ~0xfffu, .intf_at = board->display.intf & 0xfffu,
	};
	return true;
}
#define DISPCC_MDSS_CORE_GDSCR  (display->core_gdscr)
#define DISPCC_MDSS_PCLK0_CBCR  (display->pclk0_cbcr)
#define DISPCC_MDSS_MDP_CBCR    (display->mdp_cbcr)
#define DISPCC_MDSS_AHB_CBCR    (display->ahb_cbcr)
#define INTF_TIMING_ENGINE_EN   (display->intf_at + 0x000)
#define INTF_HSYNC_CTL          (display->intf_at + 0x008)      /* clocks a line << 16 | of which the pulse */
#define INTF_VSYNC_PERIOD       (display->intf_at + 0x00c)      /* clocks a frame */
#define INTF_DISPLAY_V_START    (display->intf_at + 0x01c)      /* clocks before the first line shown, and */
#define INTF_DISPLAY_V_END      (display->intf_at + 0x024)      /* ... up to the last */
#define INTF_DISPLAY_HCTL       (display->intf_at + 0x03c)
#define INTF_FRAME_LINE_COUNT_EN (display->intf_at + 0x0a8)
#define INTF_FRAME_COUNT        (display->intf_at + 0x0ac)
#define INTF_LINE_COUNT         (display->intf_at + 0x0b0)

/* ---- a look at all of it (display_probe=1) ------------------------------------------------------------------ */

/*
 * Who reads the framebuffer: the source pipes' fetch (their address, sizes, format, stride), the control path's
 * layer and flush registers and the first mixer's stages -- for showing a frame by its address (flipping) rather
 * than by writing it into the one buffer the firmware set going. The blocks as the device tree's sde node gives
 * them, from the display block at 0xae00000: sspp vig0 0x5000, dma0-2 0x25000 0x27000 0x29000; ctl0 0x16000;
 * mixer0 0x45000. Reads only.
 */
static void
probe_pipes(void)
{
	/* (a pipe that is not fetching has its clock gated by the hardware, and a read of it hangs the bus -- seen of dma1,
	 * and of dma0, which had answered once: the gating follows the pipe's idling. So each
	 * pipe's clock is forced on first, as Linux's dpu_hw_top setup_clk_force_ctrl does it -- the device tree's
	 * qcom,sde-sspp-clk-ctrl: vig0 0x2ac bit 0, dma0 0x2ac bit 8, dma1 0x2b4 bit 8, dma2 0x2c4 bit 8 in the top
	 * block at 0xae01000; its clk-status beside them -- and put back as it was after.) */
	const uint32_t block = darwin_board()->display.intf & ~0xfffffu;     /* (the interface is in the display block's megabyte) */
	struct block pipes[4] = { { "sspp_vig0", block + 0x5000, 0x1000 }, { "sspp_dma0", block + 0x25000, 0x1000 },
				  { "sspp_dma1", block + 0x27000, 0x1000 }, { "sspp_dma2", block + 0x29000, 0x1000 } };
	struct block mdp_top = { "mdp_top", block + 0x1000, 0x1000 };
	static const uint32_t clk_ctrl[4] = { 0x2ac, 0x2ac, 0x2b4, 0x2c4 }, clk_bit[4] = { 0, 8, 8, 8 };
	static const uint32_t clk_status[4] = { 0x2b0, 0x2b0, 0x2b8, 0x2c8 }, status_bit[4] = { 0, 12, 12, 12 };
	struct block ctl0 = { "ctl0", block + 0x16000, 0x1000 }, lm0 = { "lm0", block + 0x45000, 0x1000 };
	static const struct { const char *name; uint32_t at; } pipe_regs[] = {
		{ "src_size", 0x00 }, { "src_img_size", 0x04 }, { "src_xy", 0x08 }, { "out_size", 0x0c }, { "out_xy", 0x10 },
		{ "src0_addr", 0x14 }, { "src1_addr", 0x18 }, { "src_ystride0", 0x24 }, { "src_ystride1", 0x28 },
		{ "src_format", 0x30 }, { "src_unpack", 0x34 }, { "src_op_mode", 0x38 }, { "src_constant_color", 0x3c },
		{ "fetch_config", 0x48 }, { "danger_lut", 0x60 }, { "safe_lut", 0x64 }, { "sw_pix_ext_c0_lr", 0x100 },
		{ "traffic_shaper", 0x80 }, { "ubwc_static", 0x144 }, { "cdp_cntl", 0x134 }, { "multirect_opmode", 0x170 },
	};
	static const struct { const char *name; uint32_t at; } ctl_regs[] = {
		{ "layer0", 0x00 }, { "layer1", 0x04 }, { "layer2", 0x08 }, { "top", 0x14 }, { "flush", 0x18 }, { "start", 0x1c },
		{ "prepare", 0xd0 }, { "sw_reset", 0x30 }, { "layer0_ext", 0x40 }, { "layer0_ext2", 0x70 }, { "layer0_ext3", 0xa0 },
		{ "intf_active", 0xf4 }, { "cdm_active", 0xf8 }, { "fetch_pipe_active", 0xfc }, { "merge_3d_active", 0xe4 },
		{ "dsc_active", 0xe8 }, { "wb_active", 0xec }, { "intf_flush", 0x110 }, { "dsc_flush", 0x114 }, { "periph_flush", 0x128 },
	};
	announce("who reads the framebuffer: the source pipes, ctl0 and mixer 0 (0xae05000..0xae45000: NOT READ BEFORE)");
	for (int i = 0; i < 4; i++) {
		const uint32_t was = get(&mdp_top, "clk_ctrl", clk_ctrl[i]);

		get(&mdp_top, "clk_status", clk_status[i]);
		if (!(was & (1u << clk_bit[i]))) {
			put(&mdp_top, "clk_ctrl (the pipe's clock forced on)", clk_ctrl[i], was | (1u << clk_bit[i]));
			sleep_us(50);
		}
		printf("display: %s: clock status %#x (bit %u)\n", pipes[i].name, get(&mdp_top, "clk_status", clk_status[i]), status_bit[i]);
		for (unsigned r = 0; r < sizeof(pipe_regs) / sizeof(pipe_regs[0]); r++) {
			get(&pipes[i], pipe_regs[r].name, pipe_regs[r].at);
		}
		if (!(was & (1u << clk_bit[i]))) {
			put(&mdp_top, "clk_ctrl (as it was)", clk_ctrl[i], was);
		}
	}
	/* (vig0's scaler, QSEED3lite at 0xa00, answers its version, 0x3000, and the word after it; the third read hung
	 * the bus: not read) */
	for (unsigned r = 0; r < sizeof(ctl_regs) / sizeof(ctl_regs[0]); r++) {
		get(&ctl0, ctl_regs[r].name, ctl_regs[r].at);
	}
	get(&lm0, "op_mode", 0x00);
	get(&lm0, "out_size", 0x04);
	get(&lm0, "border_color_0", 0x08);
	for (int stage = 0; stage < 3; stage++) {
		get(&lm0, "stage_op", 0x20 + 0x18 * stage);
		get(&lm0, "stage_fg_alpha", 0x24 + 0x18 * stage);
		get(&lm0, "stage_bg_alpha", 0x28 + 0x18 * stage);
	}
}

/*
 * The panel is a DSI video panel (dt: qcom,mdss_dsi_m20_36_02_0a_dsc_vid: 1080 x 2400 at 120
 * frames a second, 2432 lines with the porches; or at 60 with a longer vertical front porch):
 * the display controller sends it the framebuffer over and over at the rate of its timing
 * registers, which nobody has touched since the firmware. This reads them. Each read is behind
 * a check that what it reads has its clock: the bus clock of the display's clock controller (by
 * GCC, which answers always; the firmware leaves it off, Linux keeps it on always, and so it is
 * turned on here: one write), in that controller the display block's power switch and the bus
 * clock of its registers (the firmware set the panel going and took that clock away again; it
 * is turned on here: the other write, and the last), then the timing of the interface the panel
 * hangs on (Linux's dpu_hw_intf.c has the registers' meaning) and its two counters, read twice a
 * known time apart: how many frames a second the panel is really sent. Neither clock is turned
 * off again. Every access is announced and waited for (adreno_pause), as in the newest step.
 *
 * Seen: 476 clocks a line (360 of them picture: the panel takes it compressed three to one),
 * 2432 lines a frame of which 2400 are shown, and 119.93 frames a second: the panel runs in
 * its 120 Hz mode, whatever is put into the framebuffer 60 times a second. The two counters
 * count although the register that enables them reads 0; the line counter goes from 0 to 2431,
 * 429 lines in 1.47 ms. (The first clock is found off again by the next kernel.)
 */
static void
display_probe(void)
{
	uint32_t saved_fine = bringup.fine, line, frame, shown, counting, frames[2], lines[2], bus;
	uint64_t times[2];

	bringup.step = bringup.new_from = 0;
	bringup.fine = 1;
	disp_intf = (struct block){ "intf1", display->intf_page, 0x1000 };
	announce("the display: has its clock controller its bus clock (gcc 0x127004; GCC answers always)");
	if (get(&gcc, "disp_ahb_cbcr", GCC_DISP_AHB_CBCR) & CC_CBCR_OFF) {
		announce("turn the bus clock of the display's clock controller on (gcc 0x127004 bit 0: THE ONE WRITE)");
		put(&gcc, "disp_ahb_cbcr", GCC_DISP_AHB_CBCR, rd(gcc.base + GCC_DISP_AHB_CBCR) | CC_CBCR_ENABLE);
		sleep_ms(10);
	}
	/*
	 * Turned on, the register still says the clock is off (seen: 0x8000000b). Its bit 1 is
	 * set as the firmware left it: the clock is gated by the hardware itself while nobody
	 * talks to the block, and that is what "off" then means. Linux turns the clock on the same
	 * way, never looks at this bit and reads the clock controller next; so does this, if the
	 * clock is at least asked for.
	 */
	if (!(get(&gcc, "disp_ahb_cbcr", GCC_DISP_AHB_CBCR) & CC_CBCR_ENABLE)) {
		printf("display: the display's clock controller has no bus clock, and does not get one: nothing more is read\n");
		goto out;
	}
	announce("the display block's power switch and clocks, in its clock controller (NOT READ BEFORE)");
	get(&dispcc, "mdss_mdp_cbcr", DISPCC_MDSS_MDP_CBCR);
	get(&dispcc, "mdss_pclk0_cbcr", DISPCC_MDSS_PCLK0_CBCR);
	if (!(get(&dispcc, "mdss_core_gdscr", DISPCC_MDSS_CORE_GDSCR) & CC_GDSC_PWR_ON)) {
		printf("display: the display block is without power: nothing more is read\n");
		goto out;
	}
	bus = get(&dispcc, "mdss_ahb_cbcr", DISPCC_MDSS_AHB_CBCR);
	if (bus & CC_CBCR_OFF) {
		/* (seen: the power switch on, the display's own clock and the pixel clock running, this one off: 0x80000000) */
		announce("turn the bus clock of the display block's registers on (dispcc mdss_ahb_cbcr bit 0: THE ONE WRITE THERE)");
		put(&dispcc, "mdss_ahb_cbcr", DISPCC_MDSS_AHB_CBCR, bus | CC_CBCR_ENABLE);
		sleep_ms(10);
		bus = get(&dispcc, "mdss_ahb_cbcr", DISPCC_MDSS_AHB_CBCR);
	}
	if (bus & CC_CBCR_OFF) {
		/* (Linux waits for this bit to go, and gives up if it does not: there is no clock to read the block with) */
		printf("display: the bus clock of the display block's registers does not run (%#x): nothing more is read\n", bus);
		goto out;
	}
	announce("the timing of the interface the panel hangs on (NOT READ BEFORE)");
	get(&disp_intf, "timing_engine_en", INTF_TIMING_ENGINE_EN);
	line = get(&disp_intf, "hsync_ctl", INTF_HSYNC_CTL) >> 16;
	frame = get(&disp_intf, "vsync_period", INTF_VSYNC_PERIOD);
	shown = get(&disp_intf, "display_v_end", INTF_DISPLAY_V_END) - get(&disp_intf, "display_v_start", INTF_DISPLAY_V_START);
	get(&disp_intf, "display_hctl", INTF_DISPLAY_HCTL);
	counting = get(&disp_intf, "frame_line_count_en", INTF_FRAME_LINE_COUNT_EN);
	frames[0] = get(&disp_intf, "frame_count", INTF_FRAME_COUNT);
	lines[0] = get(&disp_intf, "line_count", INTF_LINE_COUNT);
	/* the two counters together, twice, a second apart by our own clock */
	quiet = true;
	for (int i = 0, again = 0; i < 2; i++) {
		frames[i] = rd(disp_intf.base + INTF_FRAME_COUNT);
		lines[i] = rd(disp_intf.base + INTF_LINE_COUNT);
		absolutetime_to_nanoseconds(mach_absolute_time(), &times[i]);
		/* (a frame began between the two reads: once more; but not for ever, for a counter that never holds still) */
		if (rd(disp_intf.base + INTF_FRAME_COUNT) != frames[i] && again++ < 16) {
			i--;
			continue;
		}
		if (i == 0) {
			sleep_ms(1000);
		}
	}
	quiet = false;
	if (line != 0) {
		printf("display: THE DISPLAY: %u lines a frame, of which %u shown, %u clocks a line (the device tree's timing "
		    "for 120 frames a second has 2432 lines; for 60, about twice that)\n", frame / line, (shown + 1) / line, line);
	}
	printf("display: the interface's counters (frame_line_count_en %#x): frame %u line %u, then frame %u line %u %llu us "
	    "later\n", counting, frames[0], lines[0], frames[1], lines[1], (times[1] - times[0]) / 1000);
	if (line != 0 && frame >= line && frames[1] != frames[0] && times[1] > times[0]) {
		/* in thousandths of a frame a second: the frames gone by, and the part of one that the lines say */
		uint64_t per_frame = frame / line;
		uint64_t gone = (uint64_t)(frames[1] - frames[0]) * per_frame + lines[1] - lines[0];
		uint64_t rate = gone * 1000000000ull / per_frame * 1000 / (times[1] - times[0]);

		printf("display: THE PANEL IS SENT %llu.%03llu FRAMES A SECOND (%llu lines in that time)\n", rate / 1000, rate % 1000,
		    gone);
	}
	/* where the scan is, read eight times a millisecond and a bit apart: how fast it goes down the panel */
	for (int i = 0; i < 8; i++) {
		uint64_t nanos;

		absolutetime_to_nanoseconds(mach_absolute_time(), &nanos);
		printf("display: the scan: at %llu us line %u of frame %u\n", nanos / 1000 % 1000000, rd(disp_intf.base + INTF_LINE_COUNT),
		    rd(disp_intf.base + INTF_FRAME_COUNT));
		sleep_us(1300);
	}
	probe_pipes();
out:
	bringup.fine = saved_fine;
	bringup.new_from = 0;
}

/* ---- where the panel's refresh is ---------------------------------------------------------------------------- */

/*
 * Where the panel's own refresh is, for the display driver (drivers/iokit/MiniIOMobileFramebuffer.cpp,
 * boot-arg fb_scan). Renoir's panel is a command-mode one (redwood's a video one: darwin_display_scan_video() below) (the probe there, 30 October: intf1's
 * timing engine off, its frame counter counting 60.0 a second): at every tearing-effect edge of the
 * panel the display controller reads the framebuffer out to it, about 8.6 ms, its line counter going
 * 1 to 2400, and stands still at line 1 in between. The same chain of checks as the probe comes
 * first, quietly: the clock controller's bus clock (GCC), the display block's power switch, the bus
 * clock of its registers -- turned on where off, exactly the two writes the probe makes, nothing
 * else written -- and every read after that looks again that the last of them still runs.
 */
static bool scan_ready, scan_video;

/*
 * A video panel (redwood's, the probe there: intf1's timing engine on, 476 clocks a line, 2432 lines a refresh at
 * 119.93 Hz, the picture's rows on lines 12 to 2411) is read out without pause: the line counter goes 0 to 2431 and
 * round again, a row read 12 lines after its number. What follows is the same -- a band of rows written between two
 * readouts of it -- with the readouts back to back.
 */
bool
darwin_display_scan_video(void)
{
	return scan_ready && scan_video;
}


/*
 * POCO F4 (munch) L11R command-mode panel: switch from UEFI's 60 Hz to 120 Hz via DSI0 LP FIFO,
 * update INTF1 tear-check vsync count (64 default; panel_te120=40..66), vote mmcx.lvl NOM and
 * raise MDP clock to 400 MHz (PLL1 600 / 1.5). Adapted from staging munch_dsi.c and
 * edi194/hakios-alioth27@0bb9a82c (MIT/APSL).
 */
#define MUNCH_TEAR_CHECK_EN             0x284
#define MUNCH_TEAR_SYNC_CONFIG_VSYNC    0x288
#define MUNCH_TEAR_AUTOREFRESH_CONFIG   0x2b4
#define MUNCH_TEAR_COUNT_MASK           0x7ffffu
#define MUNCH_TEAR_COUNTER_AND_PIN      ((1u << 19) | (1u << 20))
#define MUNCH_DSI_CTRL                  0x004
#define MUNCH_DSI_STATUS                0x008
#define MUNCH_DSI_DMA_CTRL              0x03c
#define MUNCH_DSI_DMA_CMD_LENGTH        0x04c
#define MUNCH_DSI_TRIG_CTRL             0x084
#define MUNCH_DSI_DMA_SW_TRIGGER        0x090
#define MUNCH_DSI_INT_CTRL              0x110
#define MUNCH_DSI_TPG_CTRL              0x15c
#define MUNCH_DSI_TPG_DMA_INIT          0x17c
#define MUNCH_DSI_TPG_FIFO_RESET        0x1ec
#define MUNCH_DSI_CTRL_CMD_ON           ((1u << 0) | (1u << 2))
#define MUNCH_DMA_TRIGGER_MASK          0xfu
#define MUNCH_DMA_TRIGGER_SW            4u
#define MUNCH_DMA_CTRL_EMBEDDED         (1u << 28)
#define MUNCH_DMA_CTRL_LOW_POWER        (1u << 26)
#define MUNCH_DSI_STATUS_BUSY           7u
#define MUNCH_INT_DMA_DONE              1u
#define MUNCH_INT_ENABLES               0xaaaaaaaau
#define MUNCH_TPG_FIFO_MODE             (1u << 1 | 1u << 2 | 3u << 16)
#define MUNCH_DISPCC_PLL1               0x1000
#define MUNCH_DISPCC_MDP_RCGR           0x20c8
#define MUNCH_RCG_CMD_UPDATE            (1u << 0)

static bool
munch_vote_mmcx_nom(void)
{
	const struct darwin_board *b = darwin_board();
	vm_offset_t db_va, rsc_va;
	const struct cmd_db_header *db;
	const struct cmd_db_entry *e;
	unsigned slave = 0, len = 0, level = 0;
	const uint8_t *aux;
	bool found = false;
	uint32_t addr, val;
	const char *err;

	if (b == NULL || b->rpmh.cmd_db == 0 || b->rpmh.rsc == 0) {
		return false;
	}
	db_va = ml_io_map(b->rpmh.cmd_db, b->rpmh.cmd_db_size);
	rsc_va = ml_io_map(b->rpmh.rsc, 0x2000);
	if (db_va == 0 || rsc_va == 0) {
		return false;
	}
	db = (const struct cmd_db_header *)db_va;
	e = darwin_cmd_db_find(db, b->rpmh.cmd_db_size, "mmcx.lvl", CMD_DB_ARC, &slave);
	if (e == NULL) {
		return false;
	}
	aux = darwin_cmd_db_data(db, b->rpmh.cmd_db_size, slave, e, &len);
	if (aux == NULL || len < 2 || len > 32 || (len & 1u)) {
		return false;
	}
	for (unsigned i = 0; i < len / 2; i++) {
		unsigned c = (unsigned)aux[2 * i] | ((unsigned)aux[2 * i + 1] << 8);
		if (!found && c >= 256u) {
			level = i;
			found = true;
		}
	}
	if (!found) {
		return false;
	}
	addr = e->address;
	val = level;
	err = darwin_rpmh_send_shared(rsc_va, b->rpmh.tcs_offset, &addr, &val, 1, false);
	if (err != NULL) {
		say("munch-panel: mmcx.lvl NOM vote failed: %s\n", err);
		return false;
	}
	say("munch-panel: mmcx.lvl NOM vote (level %u) taken\n", level);
	return true;
}

static bool
munch_dsi_send_lp(vm_offset_t dsi, const uint32_t *words, unsigned count, const char *label)
{
	uint32_t saved_dma, saved_len, saved_tpg, waited;
	boolean_t intrs;
	bool running = false, idle = false;
	uint64_t until;

	if (dsi == 0 || words == NULL || count == 0 || count > 14) {
		return false;
	}
	if ((rd(dsi + MUNCH_DSI_CTRL) & MUNCH_DSI_CTRL_CMD_ON) != MUNCH_DSI_CTRL_CMD_ON ||
	    (rd(dsi + MUNCH_DSI_TRIG_CTRL) & MUNCH_DMA_TRIGGER_MASK) != MUNCH_DMA_TRIGGER_SW) {
		say("munch-panel: %s: DSI0 command mode/SW trigger unavailable\n", label);
		return false;
	}
	nanoseconds_to_absolutetime(50 * NSEC_PER_MSEC, &until);
	until += mach_absolute_time();
	while (rd(disp_intf.base + INTF_LINE_COUNT) <= 1 && mach_absolute_time() < until) {
	}
	intrs = ml_set_interrupts_enabled(FALSE);
	while (mach_absolute_time() < until) {
		uint32_t line = rd(disp_intf.base + INTF_LINE_COUNT);
		if (line > 1) {
			running = true;
		} else if (running && (rd(dsi + MUNCH_DSI_STATUS) & MUNCH_DSI_STATUS_BUSY) == 0) {
			idle = true;
			break;
		}
	}
	if (!idle) {
		(void)ml_set_interrupts_enabled(intrs);
		say("munch-panel: %s: no burst gap in 50 ms\n", label);
		return false;
	}
	saved_dma = rd(dsi + MUNCH_DSI_DMA_CTRL);
	saved_len = rd(dsi + MUNCH_DSI_DMA_CMD_LENGTH);
	saved_tpg = rd(dsi + MUNCH_DSI_TPG_CTRL);
	wr(dsi + MUNCH_DSI_INT_CTRL, (rd(dsi + MUNCH_DSI_INT_CTRL) & MUNCH_INT_ENABLES) | MUNCH_INT_DMA_DONE);
	wr(dsi + MUNCH_DSI_TPG_CTRL, MUNCH_TPG_FIFO_MODE);
	for (unsigned i = 0; i < count; i++) {
		wr(dsi + MUNCH_DSI_TPG_DMA_INIT, words[i]);
	}
	wr(dsi + MUNCH_DSI_DMA_CTRL, saved_dma | MUNCH_DMA_CTRL_EMBEDDED | MUNCH_DMA_CTRL_LOW_POWER);
	wr(dsi + MUNCH_DSI_DMA_CMD_LENGTH, count * sizeof(uint32_t));
	__builtin_arm_dsb(15);
	wr(dsi + MUNCH_DSI_DMA_SW_TRIGGER, 1);
	__builtin_arm_dsb(15);
	(void)ml_set_interrupts_enabled(intrs);
	for (waited = 0; waited < 200 && !(rd(dsi + MUNCH_DSI_INT_CTRL) & MUNCH_INT_DMA_DONE); waited++) {
		delay(100);
	}
	if (waited >= 200) {
		say("munch-panel: %s: DCS DMA timeout (status %#x)\n", label, rd(dsi + MUNCH_DSI_STATUS));
		return false;
	}
	wr(dsi + MUNCH_DSI_INT_CTRL, (rd(dsi + MUNCH_DSI_INT_CTRL) & MUNCH_INT_ENABLES) | MUNCH_INT_DMA_DONE);
	wr(dsi + MUNCH_DSI_TPG_CTRL, 0);
	wr(dsi + MUNCH_DSI_TPG_FIFO_RESET, 1);
	delay(1);
	wr(dsi + MUNCH_DSI_TPG_FIFO_RESET, 0);
	wr(dsi + MUNCH_DSI_DMA_CTRL, saved_dma);
	wr(dsi + MUNCH_DSI_DMA_CMD_LENGTH, saved_len);
	wr(dsi + MUNCH_DSI_TPG_CTRL, saved_tpg);
	__builtin_arm_dsb(15);
	return true;
}

static void
munch_panel_120hz(void)
{
	static bool done;
	/* L11R 11-bit DBV unlock: F0 5A 5A, B0 01, B7 4F, F0 A5 A5 (Xiaomi dsi-panel-l11r-38-08-0a-dsc-cmd.dtsi). */
	static const uint32_t eleven[8] = {
		0x40390003, 0xff5a5af0,
		0x40390002, 0xffff01b0,
		0x40390002, 0xffff4fb7,
		0xc0390003, 0xffa5a5f0,
	};
	uint32_t hz = 0, dcs_ok = 1, te120 = 64, mdp_mhz = 400;
	uint32_t sync, want, f0, f1;
	uint64_t t0, t1, ns;
	vm_offset_t dsi = 0;
	const struct darwin_board *b = darwin_board();

	if (done || b == NULL || b->name == NULL || strcmp(b->name, "munch") != 0) {
		return;
	}
	done = true;
	(void)PE_parse_boot_argn("fb_hz", &hz, sizeof(hz));
	(void)PE_parse_boot_argn("panel_dcs", &dcs_ok, sizeof(dcs_ok));
	if (dcs_ok == 0 || b->backlight.dsi == 0) {
		return;
	}
	dsi = ml_io_map(b->backlight.dsi, 0x1000);
	if (dsi != 0 && munch_dsi_send_lp(dsi, eleven, 8, "11-bit DBV")) {
		say("munch-panel: 11-bit brightness on (B7 4F)\n");
	}
	if (hz != 120) {
		return;
	}
	if (PE_parse_boot_argn("panel_te120", &te120, sizeof(te120)) && (te120 < 40 || te120 > 66)) {
		te120 = 64;
	}
	want = te120;
	sync = rd(disp_intf.base + display->intf_at + MUNCH_TEAR_SYNC_CONFIG_VSYNC);
	if (!(rd(disp_intf.base + display->intf_at + MUNCH_TEAR_CHECK_EN) & 1) ||
	    (sync & MUNCH_TEAR_COUNTER_AND_PIN) != MUNCH_TEAR_COUNTER_AND_PIN ||
	    (sync & MUNCH_TEAR_COUNT_MASK) == 0) {
		say("munch-panel: tear check inactive (sync %#x), staying at 60 Hz\n", sync);
		return;
	}
	if ((sync & MUNCH_TEAR_COUNT_MASK) != want) {
		static const uint32_t words[14] = {
			0x40390002, 0xffff1060,
			0x40390003, 0xff5a5af0,
			0x40390003, 0xff5a5afc,
			0x40390002, 0xffff16b0,
			0x40390002, 0xffff2ed1,
			0x40390003, 0xffa5a5fc,
			0xc0390003, 0xffa5a5f0,
		};

		if (!munch_dsi_send_lp(dsi, words, 14, "120 Hz")) {
			say("munch-panel: staying at 60 Hz\n");
			return;
		}
		wr(disp_intf.base + display->intf_at + MUNCH_TEAR_SYNC_CONFIG_VSYNC, (sync & ~MUNCH_TEAR_COUNT_MASK) | want);
		__builtin_arm_dsb(15);
		say("munch-panel: 120 Hz switch sent, tear check %#x -> %#x\n",
		    sync, rd(disp_intf.base + display->intf_at + MUNCH_TEAR_SYNC_CONFIG_VSYNC));
	} else {
		say("munch-panel: already at 120 Hz (vsync_count %u)\n", sync & MUNCH_TEAR_COUNT_MASK);
	}
	(void)PE_parse_boot_argn("mdp_clk", &mdp_mhz, sizeof(mdp_mhz));
	if (mdp_mhz == 400) {
		vm_offset_t rcg = dispcc.base + MUNCH_DISPCC_MDP_RCGR;
		uint32_t cfg = rd(rcg + 4);
		uint32_t pll_l = rd(dispcc.base + MUNCH_DISPCC_PLL1 + 0x4) & 0xffff;
		uint32_t pll_a = rd(dispcc.base + MUNCH_DISPCC_PLL1 + 0x40) & 0xffff;
		uint64_t pll_hz = (19200000ULL * pll_l) + ((19200000ULL * pll_a) >> 16);
		if ((cfg >> 8 & 7) == 4 && pll_hz == 600000000ULL && !(rd(rcg) & MUNCH_RCG_CMD_UPDATE)) {
			uint32_t want_cfg = (cfg & ~0x1fu) | 2u;
			if (want_cfg != cfg && munch_vote_mmcx_nom()) {
				wr(rcg + 4, want_cfg);
				__builtin_arm_dsb(15);
				wr(rcg, rd(rcg) | MUNCH_RCG_CMD_UPDATE);
				for (unsigned i = 0; i < 500 && (rd(rcg) & MUNCH_RCG_CMD_UPDATE); i++) {
					delay(1);
				}
				say("munch-panel: MDP 400 MHz (cfg %#x -> %#x)\n", cfg, rd(rcg + 4));
			}
		} else {
			say("munch-panel: MDP left at cfg %#x (PLL1 %llu Hz)\n", cfg, pll_hz);
		}
	}
	delay(50000);
	f0 = rd(disp_intf.base + INTF_FRAME_COUNT);
	t0 = mach_absolute_time();
	delay(200000);
	f1 = rd(disp_intf.base + INTF_FRAME_COUNT);
	t1 = mach_absolute_time();
	absolutetime_to_nanoseconds(t1 - t0, &ns);
	say("munch-panel: %u frames in %llu ms (%llu Hz), tear check %#x, autorefresh %#x\n",
	    f1 - f0, ns / NSEC_PER_MSEC, ns ? (uint64_t)(f1 - f0) * 1000000000ULL / ns : 0,
	    rd(disp_intf.base + display->intf_at + MUNCH_TEAR_SYNC_CONFIG_VSYNC),
	    rd(disp_intf.base + display->intf_at + MUNCH_TEAR_AUTOREFRESH_CONFIG));
}

bool
darwin_display_scan_start(void)
{
	uint32_t clock;

	if (scan_ready) {
		return true;
	}
	if (!darwin_board_has(DARWIN_HAS_DISPLAY_SCAN) || !display_layout_known()) {
		return false;                   /* (the board does not say where) */
	}
	need(&gcc);
	need(&dispcc);
	if (gcc.base == 0 || dispcc.base == 0) {
		return false;
	}
	clock = rd(gcc.base + GCC_DISP_AHB_CBCR);
	if (!(clock & CC_CBCR_ENABLE)) {
		wr(gcc.base + GCC_DISP_AHB_CBCR, clock | CC_CBCR_ENABLE);
		sleep_ms(10);
		if (!(rd(gcc.base + GCC_DISP_AHB_CBCR) & CC_CBCR_ENABLE)) {
			return false;
		}
	}
	if (!(rd(dispcc.base + DISPCC_MDSS_CORE_GDSCR) & CC_GDSC_PWR_ON)) {
		return false;
	}
	clock = rd(dispcc.base + DISPCC_MDSS_AHB_CBCR);
	if (clock & CC_CBCR_OFF) {
		wr(dispcc.base + DISPCC_MDSS_AHB_CBCR, clock | CC_CBCR_ENABLE);
		sleep_ms(10);
		if (rd(dispcc.base + DISPCC_MDSS_AHB_CBCR) & CC_CBCR_OFF) {
			return false;
		}
	}
	disp_intf = (struct block){ "intf1", display->intf_page, 0x1000 };
	need(&disp_intf);
	scan_ready = disp_intf.base != 0;
	scan_video = scan_ready && rd(disp_intf.base + INTF_TIMING_ENGINE_EN) != 0;   /* (its own timing: a video panel) */
	if (scan_ready && !scan_video) {
		munch_panel_120hz();
	}
	return scan_ready;
}

/* The panel interface's frame counter and the line it is reading out now (1 between frames). */
bool
darwin_display_scan(uint32_t *frame, uint32_t *line)
{
	if (!scan_ready) {
		return false;
	}
	if (dispcc.base == 0 || (rd(dispcc.base + DISPCC_MDSS_AHB_CBCR) & CC_CBCR_OFF)) {
		scan_ready = false;             /* somebody took the registers' clock: never read them again */
		return false;
	}
	*line = rd(disp_intf.base + INTF_LINE_COUNT);
	*frame = rd(disp_intf.base + INTF_FRAME_COUNT);
	return true;
}

/* ---- while the system starts ---------------------------------------------------------------------------- */

static void
show_clocks(void)
{
	uint32_t bus;

	need(&gcc);
	if (gcc.base == 0) {
		return;
	}
	bus = rd(gcc.base + GCC_DISP_AHB_CBCR);
	printf("display: the bus clock of the display's clock controller: %#x\n", bus);
	if (!(bus & CC_CBCR_ENABLE)) {
		printf("display: it is off: that controller is not read\n");
		return;
	}
	need(&dispcc);
	if (dispcc.base != 0) {
		printf("display: the display block's power switch %#x, its registers' clock %#x\n", rd(dispcc.base + DISPCC_MDSS_CORE_GDSCR),
		    rd(dispcc.base + DISPCC_MDSS_AHB_CBCR));
	}
}

void
darwin_display_scan_init(void)
{
	const bool clocks = darwin_boot_option("display_clocks"), all = darwin_boot_option("display_probe");

	if (!clocks && !all) {
		return;
	}
	if (!display_layout_known()) {
		printf("display: this board's SoC file has no display { } intf1 and clocks { }: nothing read\n");
		return;
	}
	if (clocks) {
		show_clocks();
	}
	if (all) {
		display_probe();
	}
}
