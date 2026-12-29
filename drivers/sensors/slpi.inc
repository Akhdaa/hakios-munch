/*
 * SM8250 dedicated sensor DSP (SLPI, PAS 12): boots slpi.mdt + slpi.b* into the board's
 * slpi { } reserved memory (0x88c00000, 47 MB on munch), opens GLINK channels IPCRTR and
 * fastrpcglink-apps-dsp, serves /fw/sensors/* over FastRPC (drivers/soc/fastrpc.c), and
 * starts the SSC QMI 400 hub client (drivers/sensors/ssc.c).
 * Ported for Darwin 27.2 reusing remoteproc.h / remoteproc_link.h (included at end of ssc.c).
 */
#include <sys/vnode_internal.h>
#include <sys/board/drivers.h>
#include "scm.h"
#include "board.h"
#include "mdt_loader.h"
#include "glink.h"

#define DARWIN_MMIO_EXACT
#include "mmio.h"

static LCK_GRP_DECLARE(slpi_lock_group, "darwin-slpi");
static LCK_MTX_DECLARE(slpi_dsp_lock, &slpi_lock_group);
static bool leaving, slpi_rails_asked;
static uint32_t slpi_memory, slpi_memory_size;
static const char *slpi_firmware = "fw";

DARWIN_DEFINE_LOG(slpi_say, leaving ? DARWIN_LOG_LOADER : DARWIN_LOG_KERNEL)
DARWIN_DEFINE_LOG(slpi_tell, leaving ? DARWIN_LOG_LOADER : DARWIN_LOG_BOTH)

#define BRINGUP_OF              "slpi"
#define BRINGUP_LEAVING         leaving
#define REMOTE                  "the sensor DSP (SLPI)"
#define REMOTE_LOUD             "THE SENSOR DSP (SLPI)"
#define REMOTE_HOST             3               /* SMEM_SLPI */
#define REMOTE_CLIENT           4               /* IPCC_CLIENT_SLPI */
#define REMOTE_IMAGE            "slpi"
#define REMOTE_GLINK_BELL       true
#define ITEM_SMP2P_OURS         430
#define ITEM_SMP2P_THEIRS       481
#define ITEM_CRASH_REASON       424
#define PAS_SLPI                12
#define say                     slpi_say
#include "remoteproc.h"
#undef say

static struct darwin_mdt_image slpi_image = {
	.who = "slpi", .what = "the sensor DSP", .say = slpi_say, .loud = slpi_tell, .trustzone = scm, .pas = PAS_SLPI,
};

enum { CHANNEL_QRTR, CHANNEL_FASTRPC, CHANNELS };
static struct glink_channel glink_channels[CHANNELS] = {
	[CHANNEL_QRTR] = { .name = "IPCRTR", .ours = 1, .intents = { { 0x800, 5 }, { 0x2000, 3 }, { 0x4400, 2 } } },
	[CHANNEL_FASTRPC] = { .name = "fastrpcglink-apps-dsp", .ours = 2, .intents = { { 0x40, 16 }, { 0x200, 2 } } },
};

static void
slpi_link_input(unsigned channel, const uint8_t *data, uint32_t length)
{
	if (channel == CHANNEL_FASTRPC) {
		darwin_fastrpc_input(data, length);
	}
}

#define LINK_LOCKS              slpi_lock_group
#define LINK_SAY                slpi_say
#define LINK_INPUT(ch, d, l)    slpi_link_input((ch), (d), (l))
#include "remoteproc_link.h"

static bool
slpi_rails(uint32_t level)
{
	static const char *const names[2] = { "lcx.lvl", "lmx.lvl" };

	return rails_ask(names, level);
}

static void
slpi_rails_give_back(void)
{
	if (slpi_rails_asked) {
		(void)slpi_rails(0);
		slpi_rails_asked = false;
	}
}

static void
slpi_own_power(void)
{
	lck_mtx_lock(&slpi_dsp_lock);
	slpi_rails_give_back();
	lck_mtx_unlock(&slpi_dsp_lock);
}

static bool
slpi_shutdown(const char *why)
{
	slpi_say("slpi: %s: stopping SLPI and asking TrustZone to shut it down\n", why);
	if (!leaving) {
		(void)link_end();
	}
	if (!remote_stop(&slpi_image)) {
		return false;
	}
	slpi_rails_give_back();
	return true;
}

bool
darwin_slpi_fastrpc_open(void)
{
	return glink.up && glink.channel[CHANNEL_FASTRPC].open;
}

int
darwin_slpi_fastrpc_send(const void *message, uint32_t length)
{
	if (!darwin_slpi_fastrpc_open()) {
		return ENXIO;
	}
	return darwin_glink_send(&glink, CHANNEL_FASTRPC, message, length);
}

static void
slpi_thread(__unused void *parameter, __unused wait_result_t result)
{
	uint64_t began = now_us();
	uint64_t started = 0;
	struct smp2p before;
	bool had = false, up = false, spoke = false, was_open = false;

	for (unsigned waited = 0; waited < 300 && rootvnode == NULLVP; waited++) {
		sleep_ms(200);
	}
	ipcc.phys = darwin_board()->ipc.ipcc;
	slpi_image.memory = slpi_memory;
	slpi_image.memory_size = slpi_memory_size;
	if (!darwin_mdt_read(&slpi_image, slpi_firmware, "slpi")) {
		slpi_tell("slpi: could not read %s/slpi.mdt\n", slpi_firmware);
		goto out;
	}
	if (darwin_soc_aop_open(&was_open) != NULL) {
		slpi_tell("slpi: AOP mailbox unavailable\n");
		darwin_mdt_release_files(&slpi_image);
		goto out;
	}
	if (dsp_words(&before)) {
		had = true;
		(void)remote_stop(&slpi_image);
	}
	if (!darwin_mdt_introduce(&slpi_image) || !darwin_mdt_place(&slpi_image)) {
		slpi_tell("slpi: TrustZone rejected SLPI header or placement failed\n");
		darwin_mdt_release_files(&slpi_image);
		goto out;
	}
	darwin_mdt_release_files(&slpi_image);
	static const struct smp2p_word slpi_words[2] = {
		{ OUR_WORD_STOP, 0 },
		{ "sleepstate", 1 },
	};
	if (!our_words_ready(slpi_words, 2)) {
		slpi_tell("slpi: SMP2P item %u unavailable\n", ITEM_SMP2P_OURS);
		goto out;
	}
	glink_reset();
	remote_listen();
	lck_mtx_lock(&slpi_dsp_lock);
	up = (slpi_rails_asked = slpi_rails(384)) && remote_start(&slpi_image, &started);
	if (!up) {
		slpi_rails_give_back();
	}
	lck_mtx_unlock(&slpi_dsp_lock);
	if (!up) {
		slpi_tell("slpi: TrustZone did not start SLPI\n");
		goto out;
	}
	if (!remote_watch(had ? &before : NULL, started, 10, 3, slpi_own_power, &spoke)) {
		slpi_tell("slpi: SLPI did not announce up within 10 s\n");
		lck_mtx_lock(&slpi_dsp_lock);
		(void)slpi_shutdown("did not announce up");
		lck_mtx_unlock(&slpi_dsp_lock);
		goto out;
	}
	if (!step_queues()) {
		slpi_tell("slpi: GLINK queues unavailable (desc %#x ours %#x/%u theirs %#x/%u)\n",
		    glink.descriptor, glink.ours, glink.ours_size, glink.theirs, glink.theirs_size);
		lck_mtx_lock(&slpi_dsp_lock);
		(void)slpi_shutdown("queues unavailable");
		lck_mtx_unlock(&slpi_dsp_lock);
		goto out;
	}
	if (!link_take_up()) {
		slpi_tell("slpi: GLINK/QRTR link failed\n");
		lck_mtx_lock(&slpi_dsp_lock);
		(void)slpi_shutdown("link failed");
		lck_mtx_unlock(&slpi_dsp_lock);
		goto out;
	}
	for (unsigned ms = 0; ms < 5000 && !darwin_slpi_fastrpc_open(); ms += 20) {
		sleep_ms(20);
	}
	slpi_tell("slpi: THE SENSOR DSP IS UP AND LINKED in %llu ms (node %u, %u services, fastrpc %s)\n",
	    (now_us() - began) / 1000, qrtr.peer, darwin_qrtr_services(&qrtr),
	    darwin_slpi_fastrpc_open() ? "open" : "closed");
	darwin_fastrpc_dsp_up();
	darwin_ssc_dsp_up(&qrtr.ops);
out:
	thread_terminate(current_thread());
}

void
darwin_slpi_init(void)
{
	const struct darwin_board *board = darwin_board();
	uint32_t on = 0, slpi_on = 0;
	thread_t thread;

	(void)PE_parse_boot_argn("sensors", &on, sizeof(on));
	(void)PE_parse_boot_argn("slpi", &slpi_on, sizeof(slpi_on));
	if (on == 0 && slpi_on == 0) {
		return;
	}
	if (!darwin_board_has(DARWIN_HAS_SLPI) || board->slpi.firmware == NULL || board->slpi.memory == 0 ||
	    board->slpi.memory_size == 0) {
		slpi_tell("slpi: disabled: board.dts lists no \"slpi\" feature/node\n");
		return;
	}
	if (board->rpmh.cmd_db == 0 || board->rpmh.rsc == 0 || board->ipc.aoss == 0 || board->ipc.ipcc == 0 ||
	    board->ipc.smem == 0 || board->ipc.smem_lock == 0) {
		slpi_tell("slpi: disabled: incomplete rpmh { } or ipc { } in soc.dtsi\n");
		return;
	}
	slpi_firmware = board->slpi.firmware;
	slpi_memory = board->slpi.memory;
	slpi_memory_size = board->slpi.memory_size;
	if (kernel_thread_start(slpi_thread, NULL, &thread) != KERN_SUCCESS) {
		slpi_tell("slpi: could not start SLPI thread\n");
		return;
	}
	thread_deallocate(thread);
	slpi_tell("slpi: starting SM8250 SLPI sensor DSP beside system boot (sensors=1)\n");
}

void
darwin_slpi_stop(void)
{
	if (!darwin_board_has(DARWIN_HAS_SLPI)) {
		return;
	}
	darwin_ssc_dsp_down();
	darwin_fastrpc_dsp_down();
	lck_mtx_lock(&slpi_dsp_lock);
	if (dsp_started) {
		(void)slpi_shutdown("the run is about to end");
	}
	lck_mtx_unlock(&slpi_dsp_lock);
}

void
darwin_slpi_quiesce(void)
{
	if (!darwin_board_has(DARWIN_HAS_SLPI) || !dsp_started) {
		return;
	}
	leaving = true;
	bringup.new_from = ~0u;
	(void)slpi_shutdown("the kernel is on its way back to the loader");
}
