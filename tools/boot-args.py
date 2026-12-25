#!/usr/bin/env python3
# Ported from xiongnemo/hakios-alioth 3b48dc23 (docs/alioth/boot-args.md), MIT.
# USB catalogue coverage for xiongnemo/hakios-alioth 1102b85, 36890cd and bdcb463.
"""The catalogue of every boot-argument that the kernel, the loader and user space read.

usage: tools/boot-args.py [--markdown | --lst | --symbols | --check] [--root DIR]

  (none)      the catalogue, as text, grouped by driver
  --markdown  the catalogue as docs/boot-args.md has it
  --lst       the names, as configs/boot-args.lst has them (what tools/hakios-config.py checks CONFIG_BOOTARGS against)
  --symbols   a CONFIG_ symbol for each argument that has none in the table of tools/hakios-config.py, as configs/symbols.tsv has them
              (name, kind, argument, group, layers, files, one-line meaning where the source has a documentation line for it)
  --check     exit 1 if docs/boot-args.md, configs/boot-args.lst or configs/symbols.tsv is out of date with the source (CI runs this)

Why it exists. The kernel of this port is configured on its command line, and every driver reads its own
arguments: 194 in the kernel's files, 14 in the loader, 26 in user space. A handful of them are stable switches
that tools/hakios-config.py describes (CONFIG_GPU, CONFIG_WIFI ...). The rest are the knobs of bring-up: a driver's
steps, pauses, traces, test modes. Nobody can keep a hand-written list of two hundred of them true, so this finds
them in the source: a name that a driver reads is in the catalogue, one that nobody reads is not, and the check
fails the build when the two files disagree with the code. It says WHICH driver reads an argument and WHERE; what
an argument means is in the head of that file, and for the stable ones in tools/hakios-config.py (`help SYMBOL`).

What is looked for:
  the kernel   PE_parse_boot_argn("name" ...) and PE_parse_boot_arg_str("name" ...), in xnu/files/ and in the lines
               xnu/hakios.patch adds to Apple's files
  the loader   starts_with(c, "name=...") on the payload's command line, in xnuloader/
  user space   a name given to strstr()/strncmp() on sysctl kern.bootargs, in userland/src/ (seen: sb_delay=, touch_lat=1,
               ca_vbl=1 ...), or to the Metal plug-in's helper hm_boot_arg_set("metal_m2v=1")
"""
import argparse
import collections
import glob
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

KERNEL = re.compile(r'PE_parse_boot_arg(?:n|_str)?\(\s*"([A-Za-z0-9_.\-]+)"')
# XNU's TUNABLE(type, variable, "boot-arg name", default) reads the argument at start-up, in the files of the display and GPU
# drivers (C++) and in the sandbox stand-in: static TUNABLE(uint32_t, gOnTheBeat, "fb_beat", 1). Also TUNABLE_WRITEABLE and
# TUNABLE_STR. (TUNABLE_DT, whose third argument is a device-tree path with slashes, does not match.)
STRING = re.compile(r'PE_parse_boot_arg_str\(\s*"([A-Za-z0-9_.\-]+)"')     # an argument read as text
TUNABLE = re.compile(r'\bTUNABLE\w*\(\s*[^,()]+,\s*[^,()]+,\s*"([A-Za-z0-9_.\-]+)"')
# Three drivers read their options through a small function that is given the name as a string, and the name is the
# literal at the call: option("modem_again") in hakios.mpss.c and hakios.adsp.c (a static function in each), and for
# Wi-Fi hakios_wifi_option("wifi_keep") with lx_os_option("wifi_irq") of the Linux layer in wifi/lx/src, which calls it.
# The idle preset also reads named arguments through hakios_idle_arg("bt_idle", ...).
# A scan for PE_parse_boot_argn("...") alone misses all of them (about forty names), so these are scanned too.
WRAPPED = re.compile(r'\b(?:hakios_wifi_option|lx_os_option|hakios_idle_arg)\(\s*"([a-z][a-z0-9_]*)"')
OPTION_DEF = re.compile(r'^option\(const char \*name\)', re.M)
OPTION_CALL = re.compile(r'\boption\(\s*"([a-z][a-z0-9_]*)"')
# ... and user space has its own: boot_arg("var_store") in init.c (a static function that reads sysctl kern.bootargs),
# and boot_arg_on("search_model", false) in inject_search.m.
BOOT_ARG_DEF = re.compile(r'^boot_arg(?:_on)?\(const char \*name(?:, bool otherwise)?\)', re.M)
BOOT_ARG_CALL = re.compile(r'\bboot_arg(?:_on)?\(\s*"([a-z][a-z0-9_]*)"')
LOADER = re.compile(r'(?:starts_with\((?:c|cmd|p|a|s)|dsu_token\(pi\.cmdline), "([a-z][a-z0-9_.]*)=')
# user space reads sysctl kern.bootargs into a buffer called arguments, args or argument, and looks in it with strstr:
# strstr(arguments, "gltrace_at="), strstr(args, "touch_lat=1"): the name is what stands before the =
USER = re.compile(r'(?:strstr|boot_arg_number(?:_default)?)\(\s*(?:arguments|args|argument|boot)\s*,\s*"([a-z][a-z0-9_]*)=')
# usbmount's boot_value parser and metal_allow.h's metal_allow_arg take the whole boot string and a bare key.
BOOT_VALUE = re.compile(r'\b(?:boot_value|metal_allow_arg|boot_arg_uint)\(\s*(?:args,\s*)?"([a-z][a-z0-9_]*)"')
# ... and the Metal plug-in has a helper that is given the whole word: hm_boot_arg_set("metal_m2v=1") in HakiosMetalCA.m
HM_ARG = re.compile(r'\b(?:hm_boot_arg_set|boot_word)\(\s*"([a-z][a-z0-9_]*)=')
# Based on xiongnemo/hakios-alioth 1da2607e (userland/src/inject_media.c).
# The media method table's final initializer is an optional whole-word boot argument.
MEDIA_GATE = re.compile(r',\s*"([a-z][a-z0-9_]*)=[01]"\s*\},')      # only_with "x=1", or off_with "x=0"
WORD_ARG = re.compile(r'\b(?:has_boot_arg|boot_arg)\(\s*(?:arguments|args),\s*"([a-z][a-z0-9_]*)=')

# the group an argument is listed under: by the file that reads it (the first match decides)
GROUPS = [
    ("GPU and display", r"hakios\.(adreno|gpu)\.|MiniIO(Surface|MobileFramebuffer)|munch_dsi\.c|gl_osmesa|eagl(?:_app)?\.c"),
    ("Security stand-ins", r"kern_minimac|miniamfi|MiniAppleKeyStore"),
    ("Wi-Fi", r"hakios\.(wifi|wlfw|lx|sta|apple80211)\.|^lx_[a-z0-9]+\.c$"),     # wifi/lx/src/lx_*.c: the Linux layer
    ("Cellular", r"hakios\.(mpss|ipa|cell|nas|qmi)\."),
    ("Audio and battery", r"hakios\.(adsp|audio|sound|speaker|mic|virtio_sound|battery|battguard)\."),
    ("Cameras", r"hakios\.camera\."),
    ("Compute DSP", r"hakios\.cdsp\."),
    ("Touch and buttons", r"hakios\.(goodix|input|buttons|virtio_input|munch_touch)\."),
    ("NFC and sensors", r"hakios\.munch_(nfc|slpi)\.|corenfc_server\.m"),
    ("Storage and APFS", r"hakios\.(ufs|ufshc|virtio_blk|sparse|apfs_check)\.|apfs_vfsops\."),
    ("USB", r"hakios\.(otg|usb|usbhost|usbhid|usbmsc|fs|exfat)\.|^usbmount\.c$"),
    ("Network", r"hakios\.(net|virtio_net)\."),
    ("Haptics and torch", r"hakios\.(haptic|torch)\."),
    ("Chip, thermal and PMIC", r"hakios\.(socinfo|thermal|pmic)\."),
    ("Version", r"hakios\.version\."),
    ("CPU, memory and boot", r"hakios\.cpufreq\.|GenericARMPE|loader_return|\(patch\)"),
    ("Debugging", r"user_exception_trace"),
    ("Loader", r"loader\.c"),
    ("User space", r"."),
]

# who SETS an argument when it is not the person: verified in the loader's command-line assembly and in xl
SET_BY = {
    "usbfree": "the munch loader (UEFI USB stopped for this run)",
    "ufs_shared_pa": "the loader (the address of its block-service page)",
    "battery_shared_pa": "the loader (the address of its charger page)",
    "hakios_kver": "the loader (from the payload's kernel.ver)",
    "hv_wdt_pet": "the loader, when it has armed the watchdog (the runner also passes it)",
    "epoch": "xl (the host's clock)",
    "loader_return_after": "xl (XL_SECS)",
    "sb_delay": "xl (XL_SB_DELAY)",
    # wifi=1 is "all of it, by itself": hakios_wifi_option() answers these as if they were given (wifi_lx=2 wifi_smmu=2
    # wifi_station=1 wifi_keep=1 wifi_irq=1 wifi_ba=1 wifi_wide=1) unless they are given otherwise
    "wifi_lx": "implied by wifi=1 (as 2)",
    "wifi_smmu": "implied by wifi=1 (as 2)",
    "wifi_station": "implied by wifi=1",
    "wifi_keep": "implied by wifi=1",
    "wifi_irq": "implied by wifi=1",
    "wifi_ba": "implied by wifi=1",
    "wifi_wide": "implied by wifi=1",
}


def tracked(root):
    result = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--",
                             "drivers", "devices", "socs", "xnu", "xnuloader", "userland/src", "wifi/lx/src"],
                            cwd=root, capture_output=True)
    files = {os.fsdecode(p) for p in result.stdout.split(b"\0") if p}
    if not files:
        # An exported source tree has no index of its own. Limit discovery to source directories.
        for top in ("drivers", "wifi/lx/src", "xnuloader", "xnu/files", "userland/src"):
            for dirpath, _, names in os.walk(os.path.join(root, top)):
                files.update(os.path.relpath(os.path.join(dirpath, name), root) for name in names)
        files.update(os.path.relpath(p, root) for p in glob.iglob(os.path.join(root, "xnu", "**", "*.patch"), recursive=True))
    # ... and the drivers of the SoC and device repositories checked out here (socs/*/drivers/, devices/*/drivers/, their
    # SoC layers): repositories of their own, which this one ignores, whose drivers read arguments all the same
    for top in ("socs", "devices"):
        for dirpath, _, names in os.walk(os.path.join(root, top)):
            rel = os.path.relpath(dirpath, root)
            if "/drivers" in "/" + rel.replace(os.sep, "/"):
                files.update(os.path.join(rel, n).replace(os.sep, "/") for n in names)
    return sorted(files)


def scan(root, keep=None):
    """{name: {"kernel": {files}, "loader": {files}, "user": {files}, "str": {files}}} found in the tracked source.
    `keep`, if given, is filled with {file name: text} of every source file read (the descriptions are taken from it)."""
    found = collections.defaultdict(lambda: {"kernel": set(), "loader": set(), "user": set(), "str": set()})
    for f in tracked(root):
        if not f.endswith((".c", ".cpp", ".m", ".h", ".patch")):
            continue
        try:
            text = open(os.path.join(root, f), encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        base = os.path.basename(f)
        if keep is not None and f != "xnu/hakios.patch":
            keep[base] = text
        if f.startswith("xnu/") and f.endswith(".patch"):
            text = "\n".join(l[1:] for l in text.splitlines() if l.startswith("+") and not l.startswith("+++"))
            base = "(patch)"
        # the kernel's side: where the drivers are kept (xnu/files/ until they moved to drivers/<subsystem>/) and the Linux layer
        if f.startswith(("xnu/", "drivers/", "wifi/lx/src/")) or ("/drivers/" in f and f.startswith(("socs/", "devices/"))):
            for m in KERNEL.finditer(text):
                found[m.group(1)]["kernel"].add(base)
            for m in STRING.finditer(text):
                found[m.group(1)]["str"].add(base)
            for m in WRAPPED.finditer(text):
                found[m.group(1)]["kernel"].add(base)
            for m in TUNABLE.finditer(text):
                found[m.group(1)]["kernel"].add(base)
            if OPTION_DEF.search(text):             # a file that has its own option(name): its callers name arguments
                for m in OPTION_CALL.finditer(text):
                    found[m.group(1)]["kernel"].add(base)
        if f.startswith("xnuloader/") and f.endswith(".c"):
            for m in LOADER.finditer(text):
                found[m.group(1)]["loader"].add(base)
        if f.startswith("userland/src/"):
            for m in (*USER.finditer(text), *BOOT_VALUE.finditer(text), *WORD_ARG.finditer(text)):
                found[m.group(1)]["user"].add(base)
            if base == "inject_media.c":
                for m in MEDIA_GATE.finditer(text):
                    found[m.group(1)]["user"].add(base)
            for m in HM_ARG.finditer(text):
                found[m.group(1)]["user"].add(base)
            if BOOT_ARG_DEF.search(text):
                for m in BOOT_ARG_CALL.finditer(text):
                    found[m.group(1)]["user"].add(base)
    return found


def group_of(files):
    for group, pattern in GROUPS:
        if any(re.search(pattern, f) for f in sorted(files)):
            return group
    return "User space"


def symbols(root):
    """{boot-arg: CONFIG_SYMBOL} of the table in tools/hakios-config.py."""
    out = {}
    path = os.path.join(root, "tools", "hakios-config.py")
    if os.path.isfile(path):
        for line in open(path, encoding="utf-8"):
            m = re.match(r'\s+\("([A-Z0-9_]+)", "(?:bool|int|hex|str)", "([a-z0-9_]+)"', line)
            if m:
                out[m.group(2)] = "CONFIG_" + m.group(1)
    return out


# ---- symbols: one CONFIG_ symbol for each argument the table of tools/hakios-config.py does not already have -----------------

# arguments that the loader or the runner sets, not the person (SET_BY, except the ones wifi=1 implies): no symbol
def given_by_tools(name):
    why = SET_BY.get(name, "")
    return bool(why) and not why.startswith("implied")


# arguments whose value is an address or a window: 0x... (a decimal one would be a mistake)
HEX_NAME = re.compile(r"(_pa|_base|_buffer|_addr|_mem)$|^soc_(?!ipa_fw|pas_|ipa_stream)")

COMMENT_LINE = re.compile(r"^\s*(?:/\*+|\*+/?|//+)\s?(.*)$")


def _clean(text):
    return re.sub(r"\s+", " ", text).strip(" */-:;,")


def _sentence(text, limit=150):
    text = _clean(text)
    m = re.search(r"(?<=[a-z0-9\)])\.(?:\s|$)", text)
    if m and m.start() > 30:
        text = text[:m.start()]
    if len(text) > limit:
        text = text[:limit].rsplit(" ", 1)[0]
    return text


# a description that ends like this was cut in the middle of a sentence: it is not used
UNFINISHED = re.compile(r"(,|\band|\bor|\bwhich is what|\bthe|\bof|\bto|\bwith|\bin|\bfor|\bis|\bas|\ba|\bby|\bwhere|\bthat|\bnot|\bit|\(\w*)$")

FEATURE_SECTIONS = [
    ("Fewer wakeups, idle and power", [
        ("idle_set", "0 (munch_defaults)", "1 enables the measured idle polling intervals (glink, wifi, sound, mdm, haptic, net, mic, torch, and bt_idle). Use idle_set=1 bt_idle=0 on POCO F4 to keep QCA6390 Bluetooth awake."),
        ("bt_idle", "0 (with idle_set=0)", "Bluetooth UART worker nap interval in ms while the controller sleeps (IBS). Keep 0 on POCO F4 if QCA6390 fails to acknowledge in-band wake."),
        ("gov_idle", "100 (munch_defaults)", "CPU governor idle look interval in ms while cores rest at the lowest OPP."),
        ("gov_idle_pct", "30", "CPU load threshold (10-90%) below which the governor may take idle waits."),
        ("gov_why", "1", "Report why the CPU governor could not take an idle wait. Set 0 to suppress the report."),
        ("cpufreq_hwtop", "0 (alioth: 1)", "1 caps each CPU group's frequency table at the clock read back from hardware (fixes inflated average MHz reports)."),
        ("thermal_hold", "5", "Seconds (0-60) to hold a thermal limit before stepping back up."),
        ("sleep_clock", "1 (with syssleep=1)", "0 keeps CPU clocks unchanged during system sleep."),
        ("sleep_census", "0", "1 logs which drivers keep the phone awake while the screen is off."),
        ("lowbatt", "0 (kit: 1)", "1 enables clean shutdown when battery voltage/SoC runs critically low without a charger."),
        ("lowbatt_off", "1 (kit: 0)", "With lowbatt=1: 1 powers off via PSCI SYSTEM_OFF, 0 returns to the loader so logs stay fetchable over USB."),
        ("lowbatt_mv", "3400", "Voltage threshold in mV for low-battery shutdown."),
        ("lowbatt_reads", "3", "Consecutive low-voltage readings required before shutdown."),
        ("lowbatt_force_s", "60", "Maximum seconds to wait for clean shutdown before forcing halt."),
        ("lowbatt_test", "0", "With lowbatt=1: simulates low battery after 60 s (or N s if N >= 2)."),
        ("ddr_demand", "0", "1 adjusts display-on MC0/SH0 memory votes to GPU/CPU load and touch input (requires cpufreq=1 and ddr=2)."),
        ("ddr_low", "1024", "Idle display-on memory vote while ddr_demand=1."),
        ("ddr_hold_ms", "2000", "Minimum hold time (250-60000 ms) for full memory vote while ddr_demand=1."),
        ("ddr_cpu_pct", "70", "Busiest core load (10-100%) that requests full memory bandwidth while ddr_demand=1."),
        ("keys_dark_ms", "20", "Poll side/volume buttons every 20-100 ms while the panel is blanked."),
        ("logsave_dark_ms", "100", "Poll console logs every 200-2000 ms while the panel is blanked."),
        ("sensor_dark", "0", "1 samples orientation and light once per second while blanked."),
        ("wifi_ps_dark", "0", "1 enables Wi-Fi station power save while the panel is blanked."),
        ("touch_dark_stop", "0", "1 pauses FT3658U reads while blanked and touch detection is disabled."),
        ("usb_idle_ms", "1", "Poll device-side USB every 5-200 ms while detached."),
        ("blk_wfe", "0", "1 uses WFE in the loader's block mailbox loop."),
    ]),
    ("Display, refresh rate and touch", [
        ("panel_hz", "120 (kit)", "Hardware OLED panel refresh rate (0, 60, 90, 120 Hz). Keep matched with fb_hz."),
        ("fb_hz", "120 (kit)", "CoreAnimation / software VSync rate (60, 90, 120 Hz). Keep matched with panel_hz."),
        ("fb_back", "1 (90/120 Hz kit)", "1 reserves an EFI RAM back-buffer for tear-free CPU-composited flips on TE (munch-specific; 0 uses single buffer)."),
        ("fb_direct", "1", "1 scans out matching CoreAnimation IOSurfaces directly."),
        ("fb_compose", "0 (kit: 1)", "1 blends two whole-display layers in a single CPU pass."),
        ("fb_layers_up", "0", "Raise the framebuffer's maximum composited layer count."),
        ("fr_min", "0 (alioth: 120)", "Raise UIKit frame-rate request ceilings to at least N fps (e.g. 120)."),
        ("disp_census", "0", "1 logs frame delivery while the panel sleeps and measures wake time."),
        ("disp_off_ar", "0", "1 pauses display autorefresh while the panel sleeps."),
        ("dt_buttons", "1", "0 suppresses the loader's buttons and multi-touch nodes on Munch."),
        ("tap_to_wake", "1", "0 seeds Tap to Wake off, 1 retains iOS default."),
        ("touch_wake", "3", "0 disables wake, 1 single tap, 2 double tap, 3 follows iOS Tap to Wake setting."),
        ("touch_crc0", "0", "1 accepts complete zero-CRC FT3658U frames; 2 also accepts shifted/idle-tail frames."),
        ("touch_skip_zero", "0", "1 ignores empty all-zero touch slots on replacement screens."),
        ("touch_dummy", "3", "Override SPI dummy byte count in FT3658U report reads."),
        ("touch_read_ctrl", "0xA0", "Override FT3658U report read control byte (0x80 reads without CRC)."),
    ]),
    ("GPU and Metal", [
        ("gpu_opp", "1", "1 enables full Adreno A650 OPP frequency table (305-670 MHz)."),
        ("gpu_acd", "0", "1 enables Adreno ACD (Adaptive Clock Distribution)."),
        ("gpu_hwcg", "0", "1 enables A650 hardware clock gating registers (test road)."),
        ("gpu_rail_top", "0", "1 caps/votes GPU rail at its top corner."),
        ("gpugov_pending", "1", "0 restores the old GPU governor idle rule (ignores in-flight GPU work)."),
        ("gpu_hang_forgive", "1", "0 refuses an app permanently after its first GPU hang; 1 lets it continue after reset (once per minute)."),
        ("gpu_hang_s", "2", "Seconds (1-120) before the hang watchdog resets a stalled GPU."),
        ("gpu_switch_wait", "1", "0 restores the 500 ms cap when switching GPU page tables between active apps."),
        ("gl_wrap_once", "0 (alioth: 1)", "1 hashes static CGImage-backed IOSurfaces once instead of every frame."),
        ("gl_reopen_sysmem", "1", "0 keeps split OpenGL ES batches in GMEM instead of moving them to sysmem."),
        ("gl_fbfetch_sysmem", "1", "0 keeps framebuffer-fetch OpenGL ES batches in GMEM."),
        ("appgl_bundle", "1", "0 disables fallback OpenGLES bundle/symbol lookup for app GL."),
        ("ca_metal", "0", "1 enables the experimental CoreAnimation Metal compositor in backboardd."),
        ("ca_frames", "0", "Log CoreAnimation Metal frame statistics."),
        ("ca_metal_watchdog", "0", "Watchdog for stalled CoreAnimation Metal frames."),
        ("ca_metal_ycbcr", "0", "Enable YCbCr Metal texture handling in CoreAnimation."),
        ("metal_plugin", "Maps only", "Metal discovery plug-in: on for Apple Maps by default; 1 enables all allowed apps, 0 disables."),
        ("metal_procs", "(list)", "Override process allowlist for the Metal plug-in."),
        ("metal_fd_sync_prog", "1", "0 disables the CP_WAIT_FOR_IDLE before draws whose program changes (stops A650 vertex/fragment deadlock)."),
        ("metal_fbread_samples", "1", "0 restores 1-sample framebuffer-fetch reads on MSRTT color buffers."),
        ("metal_split_locals", "1", "0 disables splitting large local arrays in AIR shaders."),
        ("metal_fp_contract", "0", "1 enables floating-point contraction in Metal shaders."),
        ("metal_memoryless", "1", "0 disables the Metal memoryless render-target capability."),
        ("metal_memoryless_pool", "0", "1 pools memoryless Metal textures across passes."),
        ("metal_tile_unresolve", "1", "0 disables tile unresolve for multisample Metal textures."),
        ("metal_pred_max", "0", "Max NIR instructions for predicating divergent if-arms (0 = Mesa default; e.g. 16 branches wider arms)."),
        ("metal_zonly_sysmem", "0", "1 renders large depth-only shadow passes in sysmem instead of tiles."),
        ("metal_mixed_sysmem", "0", "1 renders mixed attachment Metal passes in sysmem."),
        ("metal_fs_dbl_max", "0", "Max vec4 register footprint (2-1024) for 128-thread fragment waves."),
        ("metal_ir3_stats", "0", "1 prints per-shader ir3 compile/cache statistics to the console."),
        ("metal_draw_mark", "0", "1 writes per-draw progress marks for GPU hang captures."),
        ("metal_fncache_keep", "0", "Keep compiled Metal function cache entries longer."),
        ("metal_fnconst_fold", "0", "Enable function-constant folding experiment."),
        ("gpu_umem", "1", "1 (or K KB when K > 1) allocates large GPU buffers in the program's own task memory instead of the kernel data range; 0 disables."),
    ]),
    ("Wi-Fi and Cellular", [
        ("wifi_file", "1", "1 joins /redwood/fw/network automatically at boot; 0 waits for Settings > Wi-Fi."),
        ("wifi_rssi_event", "1", "1 sends APPLE80211_M_RSSI_CHANGED on link-up and every 5 s (keeps status bar Wi-Fi bars accurate)."),
        ("wifi_rssi_bounds", "0", "1 answers wifid's RSSI_BOUNDS (106) request so auto-join accepts known networks."),
        ("munch_wifi_autojoin", "0 (kit: 1)", "1 enables hk_wifijoin to re-associate known networks through wifid."),
        ("wifi_leave_quiet", "0", "1 suppresses link-down when a Wi-Fi leave finds no active link."),
        ("wifi_he", "1", "0 disables Wi-Fi 6 (HE) capability advertisement on Munch."),
        ("wifi_answers", "1", "0 refuses optional wifid SET_PROPERTY (383) and COUNTRY_CODE (51) requests."),
        ("wifi_off_wait", "300", "Milliseconds (1-10000) to wait for firmware reply on Wi-Fi off."),
        ("wifi_mimo", "0 (kit: 1)", "1 enables 2-stream Wi-Fi SMPS (MIMO) capability."), 
        ("wifi_ht_ampdu", "0 (kit: 3)", "HT A-MPDU length factor (1-3: 16, 32, 64 KB; 0 keeps driver default)."),
        ("wifi_irq", "0", "1 uses Wi-Fi radio interrupts instead of 100 ms ring polling."),
        ("munch_wifi_irq", "0", "2 enables MHI IRQ vectors 0-2 to wake the QRTR poller."),
        ("munch_cell", "0 (kit: 1)", "1 turns on the tested cellular profile (SIM, signal, SMS, calls, airplane mode, NV guard) on the X55."),
        ("munch_dsds", "0", "1 enables dual SIM (DSDS shim and second slot); 2 also logs label probes."),
        ("munch_cc_trace", "0", "1 logs CommCenter XPC request names and reply shapes (never values)."),
        ("airplane", "0", "1 starts iOS in airplane mode with Wi-Fi kept on."),
        ("bb_state", "0", "1 publishes IOKit bootstage and BasebandState for the alternate X55 CommCenter bridge."),
        ("cc_d22", "1", "0 leaves CommCenter's hardware configuration getter alone instead of answering D22/D53g."),
    ]),
    ("Camera and Compute DSP", [
        ("cam_noprimary", "1", "0 re-enables primary capture rect modification in mediaserverd."),
        ("cam_bigout", "1", "1-30 scales matching Photo-format video data output from preview every Nth frame; 0 turns off."),
        ("cam_pieces", "8 (alioth: 32)", "Splits ISP frame rendering into 1-64 worker jobs."),
        ("cam_gather", "0 (alioth: 1)", "1 processes only preview cells selected for output (2 down to quarter crop width)."),
        ("cam_stats", "4 (alioth: 8)", "Sample every Nth Bayer cell (1-32) along each axis for camera statistics."),
        ("cam_graphlog", "0", "1 logs capture graph output destinations, sizes, pixel formats and latency."),
        ("cam_layerlog", "0", "1 traces preview layer notifications, image queue slots and sizes."),
        ("cam_nofence", "0", "1 disables fence support in the mediaserverd preview image queue sink."),
        ("cam_sinklog", "0", "1 traces preview sink enqueue attempts, primary rect and first displayed frame."),
        ("cdsp", "0", "1 runs the six compute DSP checks after root mount."),
        ("board_pil_cdsp", "0x87800000", "Physical base of the cDSP firmware carveout."),
        ("board_pil_cdsp_size", "0x01400000", "Size of the cDSP firmware carveout in bytes."),
        ("cdsp_again", "0", "1 retries startup even if a previously running DSP did not acknowledge stop."),
        ("cdsp_cached", "0", "1 makes process memory and apps_mem heap pages cacheable and inner-shareable."),
        ("cdsp_call_ms", "5000", "FastRPC call timeout in milliseconds (100-60000)."),
        ("cdsp_calls", "100", "Number of timed INFO round trips in check 4 (1-1000)."),
        ("cdsp_cb_mask", "0x460", "SMMU stream match mask (0 requests exact match)."),
        ("cdsp_cb_sid", "0x1001", "SMMU stream ID for the compute context."),
        ("cdsp_create_in", "6", "Number of FastRPC INIT_CREATE inputs (4 for mainline Linux layout)."),
        ("cdsp_cx", "384", "CX rail corner requested during bring-up (0 skips the vote)."),
        ("cdsp_delay", "0", "Delay startup after root mount by 1-600 seconds."),
        ("cdsp_fd100", "0", "1 starts apps_std file numbers at 100 instead of 0."),
        ("cdsp_initmem_mb", "4", "Initial unsigned process memory in MiB (1-16)."),
        ("cdsp_ipcc", "0", "1 enables cDSP IPCC doorbells."),
        ("cdsp_listen", "1", "Seconds to listen for QRTR services during link bring-up."),
        ("cdsp_map_align", "1", "Align DSP mappings (0: 4 KiB, 1: all, 2: process memory, 3: apps_mem)."),
        ("cdsp_msgd", "0", "Enable unsigned shell FARF log (1 uses 0x1f001f, or custom mask)."),
        ("cdsp_pause", "500", "Milliseconds to pause after each new step is announced."),
        ("cdsp_quiet", "0", "1 sends only summaries to the loader log during checks."),
        ("cdsp_stage", "6", "Stop after check 1-6 and shut down the DSP."),
        ("cdsp_uri", "hvx", "Select calc to test calculator skel at check 4 and stop."),
        ("cdsp_vadsp32", "0", "1 returns only low 32 bits of apps_mem DSP address."),
        ("cdsp_vapps", "0", "1 includes host address in apps_mem heap replies."),
        ("cdsp_wait", "5", "Seconds to wait for the DSP ready indication."),
    ]),
    ("Audio, Haptics, NFC and Sensors", [
        ("amp_lead_ms", "0 (alioth: 40)", "Hold sound start back N ms (0-200) while TFA9874 amplifiers wake so clicks are not clipped."),
        ("haptic_bst_ignore", "0", "1 plays through a boost short-circuit flag alone instead of resetting the haptic chip."),
        ("haptic_trim", "stock", "Override the Munch AW86927 resonance trim (0-63)."),
        ("haptic_cap", "stock (0x80)", "Software cap for AW86927 service gain (1-0x80, clamped to stock). Alioth haptic_bst_vo is AW8697-only and not used on POCO F4."),
        ("bt_hid", "1", "0 disables Bluetooth HID keyboard/mouse forwarding via libhakios.bthid.dylib."),
        ("bt_vsc", "1", "0 disables bluetoothd 0xfd48 vendor command rewrite (safe no-op on munch Skywalk H4BC)."),
        ("bt_rpa", "0", "1 sets LE random address before LE Create Connection (safe no-op on munch Skywalk H4BC)."),
        ("bt_trace", "0", "1 logs bluetoothd HCI/SMP traffic (safe no-op on munch Skywalk H4BC)."),
        ("bt_hid_test", "0", "1 injects test Bluetooth keyboard/mouse events when bt_hid is active."),
        ("nfc", "0 (kit: 2)", "0 disables NFC, 1 runs NCI handshake, 2 starts the reader."),
        ("corenfc", "1 (with nfc=2)", "0 disables the Core NFC service."),
        ("corenfc_ndef", "0", "1 enables Core NFC NDEF reader sessions (requires nfc=2)."),
        ("nfc_poll_v", "0", "1 adds diagnostic NFC-V polling with nfc=2."),
        ("prox", "0 (kit: 1)", "1 enables SEE proximity and HID proximity if available."),
        ("ir", "2", "IR blaster on QUP0 SE2 (GPIO116, /dev/hakios-ir): 0 off, 1 probe/status only, 2 send frames via SE DMA."),
    ]),
    ("Storage, DSU and USB", [
        ("dsu_boot", "0", "1 loads a plaintext DSU system into RAM for an explicit one-shot boot."),
        ("dsu_data", "0", "1 keeps /private/var on DSU HFS+, 2 uses the DSU archive (requires verified DSU map)."),
        ("dsu_newfs", "0", "1 permits first-time formatting of a newly claimed DSU HFS+ data area."),
        ("var_hfs_new", "0", "1 permits DSU HFS+ formatting when the first block is empty."),
        ("sysapps_rescan", "0", "1 rescans and re-registers /Applications/*.app when the system image changes on a kept data volume; 2 rescans every boot."),
        ("fpd_hfs", "1", "0 disables File Provider eligibility for the Munch RAM or HFS+ data volume."),
        ("hfs_fpfs", "1", "0 disables HFS+ and RAM sync-root compatibility and neutral VFS read replies."),
        ("usb_hsphy", "0", "1 reads USB HS PHY tuning; 2 also votes on its existing rail."),
        ("usb_live", "0", "1 publishes USB volumes as separate Files locations (build with LIVEFS=1)."),
        ("usb_syslog", "0", "Stream live kernel messages and report Wi-Fi IPv4 over paired USB (usb=3)."),
        ("usbmsc_quiet", "0", "1 delays commands after attach and reduces health-check traffic."),
        ("otg_fast_ms", "250", "Sample USB host faults every 2-100 ms."),
        ("usbsh_fork", "1", "0 serves usbsh -l TCP connections sequentially instead of fork()-ing per connection."),
    ]),
    ("System and Diagnostics", [
        ("lang", "(unset)", "Seed RAM preferences before launchd (e.g. zh-Hans, zh-Hant)."),
        ("logsave", "1", "0 disables capturing the console into RAM-backed /private/var/log/hakios."),
        ("logsave_rotate", "16", "Rotate logs at N MiB and compress closed segments (0: one file per boot)."),
        ("loader_return_wall", "0", "1 counts loader_return_after on CNTVCT_EL0 so sleep still counts toward the deadline."),
        ("lsd_hrn", "1", "0 leaves +[LSHRNSupport deviceConfiguredForHRN] unpatched."),
        ("mad_eap", "0", "1 makes the 802.1X client's MobileActivation query return unavailable immediately."),
        ("mad_fast", "1", "0 disables the immediate unactivated identity reply to apsd."),
        ("iokit_miss", "1", "0 suppresses the bounded IOKit missing-provider class census."),
        ("surf_events", "0", "1 enables MiniIOSurface shared events and listener delivery."),
        ("state_shaders", "0 (alioth: 1)", "1 saves compiled shaders and Metal translations inside saved app states."),
    ]),
]

MUNCH_FEATURE_ARGS = {name: desc for _, items in FEATURE_SECTIONS for name, _, desc in items}


def describe(name, files, texts):
    """The one-line meaning of an argument, when a file that reads it has a documentation line for it: a comment that starts
    with `name=value` (or just the name) and then, after two spaces or a colon or a dash, says what it does. "" if not."""
    if name in MUNCH_FEATURE_ARGS:
        return MUNCH_FEATURE_ARGS[name]
    pattern = re.compile(r"^(?:boot-?args?[:\s]+)?(?:the )?" + re.escape(name) + r"(?:=[^\s:]*)?(?:\s{2,}|\s*:\s+|\s+--?\s+)(?:[-:]\s*)?"
                         r"([A-Za-z(].{9,})$", re.I)
    for f in sorted(files):
        lines = texts.get(f, "").splitlines()
        for i, line in enumerate(lines):
            m = COMMENT_LINE.match(line)
            hit = pattern.match(m.group(1).strip()) if m else None
            if not hit:
                continue
            text = hit.group(1)
            if i + 1 < len(lines) and len(_clean(text)) < 90 and not _clean(text).endswith("."):
                nxt = COMMENT_LINE.match(lines[i + 1])
                if nxt and nxt.group(1).strip() and not re.match(r"^[a-z0-9_]+(=|\s{2,})", nxt.group(1).strip()):
                    text += " " + nxt.group(1)
            text = _sentence(text)
            if len(text) >= 15 and not UNFINISHED.search(text) and text.count("(") == text.count(")") and not re.match(r"(and|or|then|but)", text):
                return text
    return ""


def sym_name(arg):
    return re.sub(r"[^A-Z0-9]", "_", arg.upper())


def symbol_rows(found, texts, curated):
    """[(NAME, kind, arg, group, layers, files, description)] for every argument without a symbol of its own in the table of
    tools/hakios-config.py. kind is "arg": y (= 1), a number, or a quoted string; "hex" for an address."""
    rows = []
    for arg, d in sorted(found.items()):
        if arg in curated or given_by_tools(arg):
            continue
        files = sorted(d["kernel"] | d["loader"] | d["user"])
        kind = "hex" if HEX_NAME.search(arg) else "arg"
        rows.append((sym_name(arg), kind, arg, group_of(d["kernel"] | d["loader"] | d["user"]), layers(d), ",".join(files),
                     describe(arg, d["kernel"] | d["loader"] | d["user"], texts)))
    return rows


def tsv(rows):
    return "".join("\t".join(r) + "\n" for r in rows)


def layers(d):
    return "".join(letter for key, letter in (("kernel", "k"), ("loader", "l"), ("user", "u")) if d[key])


def lst(found):
    return "".join("%s\t%s\n" % (name, layers(d)) for name, d in sorted(found.items()))


def markdown(found, config, texts=None):
    groups = collections.defaultdict(list)
    for name, d in found.items():
        groups[group_of(d["kernel"] | d["loader"] | d["user"])].append((name, d))
    lines = [
        "# Boot-arguments",
        "",
        "Made by `tools/boot-args.py --markdown`; CI fails if it is out of date with the source (`tools/boot-args.py --check`).",
        "",
        "Every argument that the kernel, the loader or user space of this port reads, and which file reads it. **%d arguments**: "
        "%d read by the kernel, %d by the loader, %d by user space (one is read in more than one place)." % (
            len(found), sum(1 for d in found.values() if d["kernel"]), sum(1 for d in found.values() if d["loader"]),
            sum(1 for d in found.values() if d["user"])),
        "",
        "## Defaults on POCO F4 (`munch`)",
        "",
        "The kernel applies `munch_defaults` (`pexpert/gen/bootargs.c`) whenever a key is absent from the command line, "
        "matching `xiongnemo/hakios-alioth`'s settled daily set except for hardware-specific values (`cpus=8`, `munch_bt=4`, "
        "`panel_hz=120 fb_hz=120 fb_back=1`, `idle_set=0 amp_lead_ms=0`). Any key set in `settings.txt` overrides the package "
        "command line at boot without rebuilding.",
        "",
        "Alioth defaults that are still off by default in `munch` code (can be enabled in `settings.txt`): "
        "`cpufreq_hwtop=1`, `gl_wrap_once=1`, `fr_min=120`, `cam_pieces=32`, `cam_gather=1`, `cam_stats=8`, "
        "`state_shaders=1`, and `idle_set=1 bt_idle=0 amp_lead_ms=40` (keeps QCA6390 Bluetooth awake).",
        "",
        "Layers: **K** the kernel, **L** the loader, **U** user space (through `sysctl kern.bootargs`). "
        "Metal reference: [Metal on the Adreno](reference/metal.md#boot-arguments).",
        "",
    ]
    for sec_title, items in FEATURE_SECTIONS:
        present = [(n, df, ds) for n, df, ds in items if n in found]
        if not present:
            continue
        lines += ["## %s" % sec_title, "", "| Boot-arg | Default | What it does |", "|---|---|---|"]
        for name, default, desc in present:
            lines.append("| `%s` | %s | %s |" % (name, default, desc.replace("|", "\\|")))
        lines.append("")
    lines += ["## Complete source catalogue", ""]
    for group in [g for g, _ in GROUPS if g in groups]:
        rows = sorted(groups[group])
        lines += ["### %s (%d)" % (group, len(rows)), ""]
        if group == "Compute DSP":
            lines += [
                "<!-- Ported from xiongnemo/hakios-alioth 3b48dc23 (docs/alioth/boot-args.md), MIT. -->",
                "The six checks cover TrustZone boot, SMP2P/GLINK and FastRPC, unsigned process creation, "
                "skel open and timed INFO calls, 128-byte HVX and VTCM, and mapped-buffer add and preview. "
                "The driver records each step with `cdsp:`, releases the process and shuts down the DSP.",
                "",
                "Use the phone's matching `cdsp.mdt`, `cdsp.bNN` and `fastrpc_shell_unsigned_3` in the local "
                "`fw-cdsp/` cache. Image assembly stages them in `/fw/cdsp` with the project's "
                "`libhakios_hvx_skel.so`. Set `CDSP=1` to include them in the small RAM image too. "
                "For `cdsp_uri=calc`, supply `libcalculator_skel.so` in that cache.",
                "",
            ]
        lines += ["| Argument | Layer | Read by | Configuration | Set by | Summary |", "|---|---|---|---|---|---|"]
        for name, d in rows:
            files = sorted(d["kernel"] | d["loader"] | d["user"])
            summary = describe(name, d["kernel"] | d["loader"] | d["user"], texts).replace("|", "\\|") if texts is not None else ""
            lines.append("| `%s` | %s | %s | %s | %s | %s |" % (
                name, "".join(x.upper() for x in layers(d)), ", ".join("`%s`" % f for f in files),
                "`%s`" % config[name] if name in config else "", SET_BY.get(name, ""), summary))
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    what = ap.add_mutually_exclusive_group()
    what.add_argument("--markdown", action="store_true")
    what.add_argument("--lst", action="store_true")
    what.add_argument("--symbols", action="store_true")
    what.add_argument("--check", action="store_true")
    ap.add_argument("--root", default=ROOT)
    args = ap.parse_args()
    root = os.path.abspath(args.root)
    texts = {}
    found = scan(root, keep=texts)
    config = symbols(root)
    rows = symbol_rows(found, texts, set(config))
    for row in rows:
        config[row[2]] = "CONFIG_" + row[0]

    if args.markdown:
        sys.stdout.write(markdown(found, config, texts))
    elif args.symbols:
        sys.stdout.write(tsv(rows))
    elif args.lst:
        sys.stdout.write(lst(found))
    elif args.check:
        bad = 0
        for rel, want in (("docs/boot-args.md", markdown(found, config, texts)), ("configs/boot-args.lst", lst(found)),
                          ("configs/symbols.tsv", tsv(rows))):
            path = os.path.join(root, rel)
            have = open(path, encoding="utf-8", newline="").read().replace("\r\n", "\n") if os.path.isfile(path) else None
            if have != want:
                bad += 1
                print("boot-args: %s is %s: run  tools/boot-args.py --%s > %s" % (
                    rel, "missing" if have is None else "out of date with the source", "markdown" if rel.endswith(".md") else "symbols" if rel.endswith(".tsv") else "lst", rel))
        unknown = sorted(a for a in config if a not in found)
        for a in unknown:
            bad += 1
            print("boot-args: the configuration table names %s, which no driver reads" % a)
        if not bad:
            print("boot-args: %d arguments; docs/boot-args.md and configs/boot-args.lst are current; every configuration symbol "
                  "is an argument that is read" % len(found))
        sys.exit(1 if bad else 0)
    else:
        by = collections.defaultdict(list)
        for name, d in found.items():
            by[group_of(d["kernel"] | d["loader"] | d["user"])].append((name, d))
        for group in [g for g, _ in GROUPS if g in by]:
            print("%s (%d)" % (group, len(by[group])))
            for name, d in sorted(by[group]):
                print("  %-26s %-3s %s" % (name, layers(d).upper(), ", ".join(sorted(d["kernel"] | d["loader"] | d["user"]))))


if __name__ == "__main__":
    main()
