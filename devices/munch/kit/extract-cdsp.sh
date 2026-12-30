#!/usr/bin/env bash
# extract-cdsp.sh - pull the POCO F4 (munch) compute-DSP firmware from Android over adb (read only).
#
# It writes into DEST (default: $MUNCH_FW_DIR/fw-cdsp, else $HOME/fw-munch-dontshare/fw-cdsp,
# the kit's firmware cache; assemble.sh imports fw-cdsp from there through FW_FROM):
#   cdsp.mdt, cdsp.bNN          from /vendor/firmware_mnt/image/cdsp.*
#   fastrpc_shell_unsigned_3    from /vendor/dsp/cdsp/fastrpc_shell_unsigned_3
# Existing libhakios_hvx_skel.so and libcalculator_skel.so in DEST are kept.
#
# usage: bash extract-cdsp.sh [DEST]       ADB=path/to/adb overrides adb in PATH
set -euo pipefail

A=${ADB:-adb}
cache=${MUNCH_FW_DIR:-$HOME/fw-munch-dontshare}
dest=${1:-$cache/fw-cdsp}
case "$dest" in
	/*) ;;
	*) dest=$PWD/$dest ;;
esac
die() { echo "extract-cdsp: $*" >&2; exit 1; }

command -v "$A" > /dev/null 2>&1 || die "no adb ('$A'): install Android platform-tools or set ADB=path/to/adb"
[ "$("$A" get-state 2>/dev/null | tr -d '\r')" = device ] ||
	die "no phone in Android on adb (USB debugging on, this PC allowed)"
dev=$("$A" shell getprop ro.product.device 2>/dev/null | tr -d '\r') || die "cannot query the phone over adb"
[ "$dev" = munch ] || die "this is for the POCO F4 (munch); the phone is '$dev'"
root_id=$("$A" shell su -c id </dev/null 2>/dev/null | tr -d '\r') || die "no root: allow su for the shell on the phone (Magisk, KernelSU)"
[[ "$root_id" == *uid=0* ]] || die "no root: allow su for the shell on the phone (Magisk, KernelSU)"
echo "extract-cdsp: $("$A" shell getprop ro.build.version.incremental 2>/dev/null | tr -d '\r') on a munch"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/extract-cdsp.XXXXXX")
cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT
stage=$tmp/fw-cdsp
mkdir -p "$stage"

# The same raw root-tar path pull-firmware.sh uses (exec-out avoids adb shell mangling bytes on Windows).
fetch_tar() {
	local file=$1 script=$2
	"$A" exec-out "su -c '$script'" > "$file" || return 1
	[ -s "$file" ] || return 0
	if ! tar -tf "$file" > /dev/null 2>&1; then
		echo "extract-cdsp: the phone's tar stream is broken ($(wc -c < "$file") bytes; it starts:" \
		    "$(head -c 120 "$file" | tr -c '[:print:]' '.')" >&2
		return 1
	fi
}
optional_rtar() {
	local dir=$1 to=$2 patterns=$3
	fetch_tar "$tmp/part.tar" "[ -d $dir ] || exit 0; cd $dir || exit 1; set --; for f in $patterns; do if [ -e \"\$f\" ] || [ -L \"\$f\" ]; then set -- \"\$@\" \"\$f\"; fi; done; if [ \"\$#\" -gt 0 ]; then tar -cf - \"\$@\" 2>/dev/null; fi" || return 1
	if [ -s "$tmp/part.tar" ]; then
		mkdir -p "$to"
		tar -C "$to" -xf "$tmp/part.tar"
	fi
}

echo "extract-cdsp: reading /vendor/firmware_mnt/image/cdsp.*"
optional_rtar /vendor/firmware_mnt/image "$stage" 'cdsp.*' || die "could not read the cDSP image from the phone"
if [ ! -s "$stage/cdsp.mdt" ] || ! compgen -G "$stage/cdsp.b[0-9][0-9]" > /dev/null; then
	die "the phone did not supply a split cDSP image (cdsp.mdt and cdsp.bNN)"
fi
echo "extract-cdsp: reading /vendor/dsp/cdsp/fastrpc_shell_unsigned_3"
optional_rtar /vendor/dsp/cdsp "$stage" 'fastrpc_shell_unsigned_3' || die "could not read fastrpc_shell_unsigned_3 from the phone"
[ -s "$stage/fastrpc_shell_unsigned_3" ] || echo "extract-cdsp: warning: no unsigned cDSP shell on the phone (check 3 will be unavailable)" >&2

mkdir -p "$(dirname -- "$dest")"
for name in libhakios_hvx_skel.so libcalculator_skel.so; do
	if [ -s "$dest/$name" ]; then cp -p -- "$dest/$name" "$stage/$name"; fi
done
find "$stage" ! -type l -exec chmod u+rw,go+r {} +

prev=$tmp/previous-fw-cdsp
if [ -e "$dest" ] || [ -L "$dest" ]; then mv -T -- "$dest" "$prev"; fi
if ! mv -T -- "$stage" "$dest"; then
	if [ -e "$prev" ] || [ -L "$prev" ]; then mv -T -- "$prev" "$dest" || true; fi
	die "could not move the extracted firmware into $dest"
fi
echo "extract-cdsp: wrote $dest"
ls -1 "$dest"
echo "extract-cdsp: $(find "$dest" -maxdepth 1 -type f -name 'cdsp.b[0-9][0-9]' | wc -l) segments, $(du -sh "$dest" | cut -f1)"
echo "extract-cdsp: run the kit assembly again; FW_FROM imports $dest under fw-cdsp"
