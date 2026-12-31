#!/usr/bin/env bash
# darwin/tools/install-dsu.sh -- Install a Darwin/iOS 27 APFS system image into Android DSU safely.
#
# Combines the unified single-slot DSU layout and detached setsid + --finish recovery from
# melvincarroz/ios-hyper (tools/ios-hyper/phone/install-system.sh) with the APFS superblock
# validation and SHA-256 staging verification from origin/staging (devices/munch/kit/dsu.ps1).
#
# Layout (decimal GB, matching Settings storage size and future dsu-darwin /private/var area):
#   system_gsi:   [0 .. 7.79 GiB) = read-only system APFS (aligned 4 KiB blocks, < 2042368 blocks)
#                 [7.79 GiB .. SIZE) = zero-padded reserved space for persistent /private/var
#   userdata_gsi: 1 GiB (Android gsi_tool minimum slot)
#
# Usage:
#   darwin/tools/install-dsu.sh SYSTEM.apfs [32|64|128|256] [--dry-run]
#   darwin/tools/install-dsu.sh --status
#   darwin/tools/install-dsu.sh --finish
#   darwin/tools/install-dsu.sh --wipe
#
# Environment:
#   ADB            adb binary (auto-selects adb.exe from WSL when adb is unavailable)
#   ANDROID_SERIAL optional target serial passed as -s
#   DSU_POLL       poll interval in seconds (default 5)
#   DSU_TRIES      max reconnect attempts while waiting for Android (default 180)
#
# SAFETY: Immediately runs "gsi_tool disable" both inside the detached on-device install script
# and in finish() with up to 6 retries, then verifies "gsi_tool status" reports disabled so
# Android never tries to boot the APFS image as an Android GSI.
set -euo pipefail

die() { echo "install-dsu.sh: $*" >&2; exit 1; }

pick_adb() {
	if [ -n "${ADB:-}" ]; then
		echo "$ADB"
		return
	fi
	if command -v adb >/dev/null 2>&1; then
		if [ "$(adb get-state 2>/dev/null | tr -d '\r')" = device ]; then
			echo adb
			return
		fi
	fi
	if command -v adb.exe >/dev/null 2>&1; then
		echo adb.exe
		return
	fi
	command -v adb >/dev/null 2>&1 && { echo adb; return; }
	die "neither adb nor adb.exe found in PATH"
}

ADB_BIN=$(pick_adb)
ADB_ARGS=()
if [ -n "${ANDROID_SERIAL:-}" ]; then
	ADB_ARGS=(-s "$ANDROID_SERIAL")
fi

POLL=${DSU_POLL:-5}
TRIES=${DSU_TRIES:-180}
STORE_BLOCKS=2042368
STORE_BYTES=$((STORE_BLOCKS * 4096))
USERDATA_BYTES=1073741824
KEEP_FREE_BYTES=$((16 * 1024 * 1024 * 1024))

WORK=/data/local/tmp/hakios-dsu
TMP=$WORK/system.img
ISCRIPT=$WORK/install.sh
ILOG=$WORK/install.log
IRC=$WORK/install.rc
IPID=$WORK/install.pid

ad() { "$ADB_BIN" "${ADB_ARGS[@]}" "$@" | tr -d '\r'; }
su_() { "$ADB_BIN" "${ADB_ARGS[@]}" exec-out su -c "$1" | tr -d '\r'; }
adb_src() {
	case "$ADB_BIN" in
		*.exe|*.EXE) wslpath -w "$1" ;;
		*) printf '%s\n' "$1" ;;
	esac
}

in_android() {
	[ "$("$ADB_BIN" "${ADB_ARGS[@]}" get-state 2>/dev/null | tr -d '\r')" = device ] &&
		[ "$(su_ 'getprop sys.boot_completed' 2>/dev/null)" = 1 ] &&
		[ "$(su_ 'id -u' 2>/dev/null)" = 0 ]
}

wait_android() {
	local try=0
	until in_android; do
		try=$((try + 1))
		[ "$try" -le "$TRIES" ] || die "phone did not return in Android with root. Reconnect USB debugging and run: darwin/tools/install-dsu.sh --finish"
		sleep "$POLL"
	done
}

RUNNING="grep -q hakios-dsu/install /proc/\$(cat $IPID 2>/dev/null)/cmdline 2>/dev/null && echo yes"

ask() {
	local out try
	for try in 1 2 3 4 5 6; do
		wait_android
		out=$(su_ "$1; echo \"rc=\$?\"") || out=
		case $out in *rc=*) printf '%s\n' "$out"; return 0 ;; esac
		sleep "$POLL"
	done
	die "phone keeps disconnecting. Once stable in Android, run: darwin/tools/install-dsu.sh --finish"
}

check_apfs_image() {
	local img=$1
	[ -s "$img" ] || die "missing or empty image: $img"
	python3 - "$img" "$STORE_BYTES" <<'PY'
import os, struct, sys

path = sys.argv[1]
store_bytes = int(sys.argv[2])
size = os.path.getsize(path)
if size < 4096 or (size % 4096) != 0:
    sys.exit(f"image size {size} is not a positive multiple of 4096 bytes")
if size >= store_bytes:
    sys.exit(f"image ({size} bytes) reaches or exceeds reserved data area at {store_bytes} bytes")
with open(path, "rb") as f:
    head = f.read(4096)
if len(head) != 4096 or head[32:36] != b"NXSB":
    sys.exit("image does not start with an APFS container superblock (NXSB)")
block_size, block_count = struct.unpack_from("<IQ", head, 36)
if block_size < 4096 or block_size > 65536 or (block_size & (block_size - 1)) != 0:
    sys.exit(f"unexpected APFS block size {block_size}")
if (size % block_size) != 0 or block_count * block_size != size:
    sys.exit(f"image length {size} disagrees with APFS container geometry ({block_count} * {block_size})")
print(f"APFS verified: {size} bytes ({size / (1024**2):.2f} MiB, block_size={block_size}, blocks={block_count})")
PY
}

show_status() {
	in_android || die "no rooted Android device on $ADB_BIN (check USB debugging and root grant for Shell)"
	echo "=== Device ==="
	echo "  product.device: $(ad shell getprop ro.product.device)"
	echo "  virtual_ab:     $(ad shell getprop ro.virtual_ab.enabled)"
	echo "  dsu_running:    $(ad shell getprop ro.gsid.image_running)"
	echo "=== gsi_tool status ==="
	su_ 'gsi_tool status' | sed 's/^/  /'
	echo "=== /data free space ==="
	su_ 'df -h /data' | sed 's/^/  /'
	echo "=== DSU files ==="
	su_ 'ls -lh /data/gsi/dsu /data/gsi/dsu/dsu /metadata/gsi/dsu /metadata/gsi/dsu/dsu 2>&1 || true' | sed 's/^/  /'
}

finish() {
	local out status disabled try
	echo "install-dsu.sh: checking Android DSU state and ensuring Android boot stays disabled..."
	out=$(ask 'getprop ro.gsid.image_running')
	[ "$(printf '%s\n' "$out" | sed -n 1p)" != 1 ] || die "phone booted from DSU! Reboot back into Android, then run: darwin/tools/install-dsu.sh --finish"
	while [ "$(ask "$RUNNING" | sed -n 1p)" = yes ]; do sleep "$POLL"; done
	out=$(ask 'gsi_tool status')
	status=$(printf '%s\n' "$out" | grep -v '^rc=' | sed -n 1p) || status=
	if [ "$status" != installed ]; then
		out=$(ask "tail -c 600 $ILOG 2>/dev/null | tr '\\r' '\\n' | tail -n 8" | grep -v '^rc=') || out=
		if [ -n "$out" ]; then
			echo "install-dsu.sh: gsi_tool output on phone:"
			printf '%s\n' "$out" | sed 's/^/  /'
		fi
		ask "rm -rf $WORK" >/dev/null || true
		die "DSU is not installed (gsi_tool status: ${status:-unknown}). Clean up with: darwin/tools/install-dsu.sh --wipe"
	fi
	for try in 1 2 3 4 5 6; do
		out=$(ask 'gsi_tool disable')
		[ "$(printf '%s\n' "$out" | tail -n 1)" = rc=0 ] && break
		[ "$try" = 6 ] && die "DSU is installed but NOT disabled! Run: adb shell su -c 'gsi_tool disable' BEFORE rebooting!"
		sleep "$POLL"
	done
	out=$(ask 'gsi_tool status' | grep -v '^rc=') || out=
	printf '%s\n' "$out" | sed 's/^/  /'
	disabled=$(printf '%s\n' "$out" | grep -c 'disabled' || true)
	[ "$disabled" -ge 1 ] || die "gsi_tool status did not confirm 'disabled'! Run: adb shell su -c 'gsi_tool disable' BEFORE rebooting!"
	ask "rm -rf $WORK" >/dev/null || true
	echo "install-dsu.sh: DSU installed and DISABLED for Android boot."
	echo "install-dsu.sh: boot Darwin from flash with:"
	echo "  ./bench enter && ./bench ramdisk \$IOS/flashboot.apfs"
	echo "  BENCH_RAMDISK=\$IOS/root26-darwin.apfs BENCH_CMDLINE=\"ufs=2 ufs_native=1 ufs_write=1 root_apfs=ufs_darwin var_flash=ufs\" ./bench run"
	echo "install-dsu.sh: for future system updates keeping /private/var intact: darwin/tools/update-dsu.py SYSTEM.apfs --write"
}

usage() {
	cat <<'EOF'
Usage:
  darwin/tools/install-dsu.sh SYSTEM.apfs [32|64|128|256] [--dry-run]
  darwin/tools/install-dsu.sh --status
  darwin/tools/install-dsu.sh --finish
  darwin/tools/install-dsu.sh --wipe
EOF
}

case "${1:-}" in
	-h|--help|'')
		usage
		exit 0 ;;
	--status)
		show_status
		exit 0 ;;
	--finish)
		finish
		exit 0 ;;
	--wipe)
		in_android || die "no rooted Android device on $ADB_BIN"
		[ "$(ad shell getprop ro.gsid.image_running)" != 1 ] || die "cannot wipe while booted inside DSU"
		su_ 'gsi_tool disable >/dev/null 2>&1 || true; gsi_tool wipe'
		su_ 'gsi_tool status'
		exit 0 ;;
esac

IMG=$1
shift
GB=32
DRY_RUN=0
while [ $# -gt 0 ]; do
	case "$1" in
		32|64|128|256) GB=$1 ;;
		--dry-run) DRY_RUN=1 ;;
		*) die "unknown argument: $1" ;;
	esac
	shift
done

check_apfs_image "$IMG"
ISZ=$(stat -c %s "$IMG")
SIZE=$((GB * 1000000000))
PAD=$((SIZE - ISZ))
[ "$PAD" -gt 0 ] || die "image ($ISZ) is larger than target DSU size ($SIZE)"

in_android || die "no rooted Android device on $ADB_BIN (enable USB debugging and grant Shell root)"
DEV=$(ad shell getprop ro.product.device)
[ "$(ad shell getprop ro.gsid.image_running)" != 1 ] || die "phone is currently running from DSU; reboot to Android first"

STATUS=$(su_ 'gsi_tool status' | sed -n 1p)
[ "$STATUS" != installed ] || die "a DSU is already installed (gsi_tool status: installed). Wipe first with --wipe if replacing it."

FREE=$(su_ 'df -k /data | tail -1' | awk '{print $4 * 1024}')
[ -n "$FREE" ] && [ "$FREE" -gt 0 ] 2>/dev/null || die "could not determine free space on /data"
NEED=$((SIZE + ISZ + KEEP_FREE_BYTES))
FREE_GB=$((FREE / 1000000000))
NEED_GB=$((NEED / 1000000000))

echo "install-dsu.sh: plan"
echo "  device:       $DEV (adb: $ADB_BIN)"
echo "  image:        $IMG ($ISZ bytes)"
echo "  system_gsi:   $SIZE bytes (${GB} GB decimal; offset 0..$ISZ image + $PAD zero pad)"
echo "  userdata_gsi: $USERDATA_BYTES bytes (1 GiB)"
echo "  /data free:   ${FREE_GB} GB (need >= ${NEED_GB} GB including temp copy + 16 GB headroom)"
echo "  safety:       gsi_tool install --no-reboot followed immediately by gsi_tool disable"

[ "$FREE" -ge "$NEED" ] || die "/data has ${FREE_GB} GB free; need at least ${NEED_GB} GB for a ${GB} GB DSU + temp copy + 16 GB headroom"

if [ "$DRY_RUN" = 1 ]; then
	echo "install-dsu.sh: --dry-run complete (nothing written to phone)."
	exit 0
fi

LOCAL_SHA=$(sha256sum "$IMG" | awk '{print $1}')
echo "install-dsu.sh: local SHA-256 = $LOCAL_SHA"
su_ "rm -rf $WORK && mkdir -p $WORK && chmod 700 $WORK"

echo "install-dsu.sh: pushing $IMG to $TMP..."
"$ADB_BIN" "${ADB_ARGS[@]}" push "$(adb_src "$IMG")" "$TMP"

REMOTE_SHA=$(su_ "sha256sum $TMP" | awk '{print $1}')
[ "$REMOTE_SHA" = "$LOCAL_SHA" ] || { su_ "rm -rf $WORK" >/dev/null || true; die "SHA-256 mismatch on phone (got $REMOTE_SHA, want $LOCAL_SHA)"; }
echo "install-dsu.sh: phone staging SHA-256 verified."

LOCAL_SCRIPT=$(mktemp)
trap 'rm -f "$LOCAL_SCRIPT"' EXIT
cat >"$LOCAL_SCRIPT" <<EOF
#!/system/bin/sh
echo \$\$ > $IPID
rm -f $IRC
{ cat $TMP; head -c $PAD /dev/zero; } | gsi_tool install --gsi-size $SIZE --userdata-size $USERDATA_BYTES --no-reboot > $ILOG 2>&1
rc=\$?
echo "install-rc=\$rc" >> $ILOG
gsi_tool disable >> $ILOG 2>&1
drc=\$?
echo "disable-rc=\$drc" >> $ILOG
if [ "\$rc" -ne 0 ]; then
	gsi_tool cancel >> $ILOG 2>&1
	gsi_tool wipe >> $ILOG 2>&1
fi
echo "\$rc" > $IRC
rm -f $IPID
EOF

"$ADB_BIN" "${ADB_ARGS[@]}" push "$(adb_src "$LOCAL_SCRIPT")" "$ISCRIPT" >/dev/null || die "failed to push on-device install script"
BOOT_BEFORE=$(su_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | tr -d '[:space:]') || BOOT_BEFORE=
su_ "chmod 700 $ISCRIPT && rm -f $IPID $IRC $ILOG" >/dev/null || true

START_CMD="setsid sh $ISCRIPT >/dev/null 2>&1 </dev/null & i=0
while [ ! -s $IPID ] && [ ! -s $IRC ] && [ \$i -lt 20 ]; do sleep 0.5; i=\$((i + 1)); done
if [ -s $IPID ] || [ -s $IRC ]; then echo install-started; else echo install-not-started; fi"

case "$(su_ "$START_CMD")" in
	*install-not-started*)
		su_ "rm -rf $WORK" >/dev/null || true
		die "phone did not start the detached install script; nothing was installed" ;;
esac

echo "install-dsu.sh: detached gsi_tool install running on phone (safe if USB hiccups)..."
SHOWN=
MISSING=0
AWAY=0
RC=
while :; do
	BOOT_NOW=$(su_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | tr -d '[:space:]') || BOOT_NOW=
	if [ -n "$BOOT_BEFORE" ] && [ -n "$BOOT_NOW" ] && [ "$BOOT_NOW" != "$BOOT_BEFORE" ]; then
		echo
		echo "install-dsu.sh: phone rebooted during install; checking resulting DSU state..."
		RC=
		break
	fi
	RC=$(su_ "cat $IRC 2>/dev/null" | tr -d '[:space:]') || RC=
	LINE=$(su_ "tail -c 160 $ILOG 2>/dev/null" | tr '\r' '\n' | tail -n 1 | tr -d '\r') || LINE=
	if [ -n "$LINE" ] && [ "$LINE" != "$SHOWN" ]; then
		printf '  %s\n' "$LINE"
		SHOWN=$LINE
	fi
	case "$RC" in
		''|*[!0-9]*)
			RC=
			if [ "$("$ADB_BIN" "${ADB_ARGS[@]}" get-state 2>/dev/null | tr -d '\r')" = device ]; then
				AWAY=0
				if [ "$(su_ "$RUNNING")" = yes ]; then MISSING=0; else MISSING=$((MISSING + 1)); fi
				[ "$MISSING" -lt 3 ] || break
			else
				AWAY=$((AWAY + 1))
				[ "$AWAY" -le "$TRIES" ] || break
			fi ;;
		*) break ;;
	esac
	sleep "$POLL"
done

case "$RC" in
	0) echo "install-dsu.sh: on-device gsi_tool install exited 0." ;;
	'') echo "install-dsu.sh: connection dropped or phone restarted; running finish()..." ;;
	*) echo "install-dsu.sh: on-device gsi_tool install exited $RC; inspecting state..." ;;
esac

finish
