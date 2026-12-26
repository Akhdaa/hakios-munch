#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Package the standalone on-device Absinthe/NAC signer (munch_nacd) as a rootless Sileo .deb (iphoneos-arm64).
set -euo pipefail

if (( $# < 3 || $# > 4 )); then
    echo "usage: mk-nacd-deb.sh BIN NOTICE_FILE OUT_DIR [VERSION]" >&2
    exit 2
fi

BIN="$1"
NOTICE_FILE="$2"
OUT_DIR="$3"
VER="${4:-0.1.0}"

[ -s "$BIN" ] || { echo "mk-nacd-deb: missing binary: $BIN" >&2; exit 1; }
[ -s "$NOTICE_FILE" ] || { echo "mk-nacd-deb: missing NOTICE: $NOTICE_FILE" >&2; exit 1; }
[[ $VER =~ ^[0-9][A-Za-z0-9.+~-]*$ ]] || { echo "mk-nacd-deb: invalid Debian version: $VER" >&2; exit 1; }

PREFIX="/var/jb"
STATE_DIR="/var/jb/var/nabu_auth"
LOG_DIR="/var/jb/tmp"
BIN_PATH="${PREFIX}/usr/sbin/munch_nacd"
PLIST_PATH="${PREFIX}/Library/LaunchDaemons/org.munch.nacd.plist"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

pdir="$stage${PREFIX}"
mkdir -p "$stage/DEBIAN" "$pdir/usr/sbin" "$pdir/Library/LaunchDaemons" "$pdir/usr/share/doc/org.munch.nacd" "$OUT_DIR"

install -m 0755 "$BIN" "$pdir/usr/sbin/munch_nacd"
install -m 0644 "$NOTICE_FILE" "$pdir/usr/share/doc/org.munch.nacd/NOTICE"

cat > "$pdir/Library/LaunchDaemons/org.munch.nacd.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>KeepAlive</key>
	<true/>
	<key>Label</key>
	<string>org.munch.nacd</string>
	<key>ProgramArguments</key>
	<array>
		<string>${BIN_PATH}</string>
		<string>--port</string>
		<string>19836</string>
		<string>--state-dir</string>
		<string>${STATE_DIR}</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>${LOG_DIR}/munch-nacd-stderr.log</string>
	<key>StandardOutPath</key>
	<string>${LOG_DIR}/munch-nacd-stdout.log</string>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>UserName</key>
	<string>root</string>
</dict>
</plist>
PLIST
chmod 0644 "$pdir/Library/LaunchDaemons/org.munch.nacd.plist"

cat > "$stage/DEBIAN/control" <<CTRL
Package: org.munch.nacd
Name: munch-nacd (On-Device NAC Signer)
Version: ${VER}
Architecture: iphoneos-arm64
Maintainer: Akhdaa <Akhdaa@users.noreply.github.com>
Author: Akhdaa (ported from tiann/iauth)
Section: System
Description: Standalone on-device Absinthe/NAC signing HTTP daemon on 127.0.0.1:19836 (ported from tiann/iauth).
CTRL
chmod 0644 "$stage/DEBIAN/control"

cat > "$stage/DEBIAN/postinst" <<POST
#!/bin/sh
mkdir -p "${STATE_DIR}" "${LOG_DIR}"
chmod 0755 "${BIN_PATH}"
chmod 0644 "${PLIST_PATH}"
launchctl unload -w "${PLIST_PATH}" 2>/dev/null || true
launchctl load -w "${PLIST_PATH}" 2>/dev/null || true
exit 0
POST
chmod 0755 "$stage/DEBIAN/postinst"

cat > "$stage/DEBIAN/prerm" <<PRE
#!/bin/sh
launchctl unload -w "${PLIST_PATH}" 2>/dev/null || true
exit 0
PRE
chmod 0755 "$stage/DEBIAN/prerm"

out="$OUT_DIR/org.munch.nacd_${VER}_iphoneos-arm64.deb"
dpkg-deb -Zgzip --root-owner-group -b "$stage" "$out"
echo "mk-nacd-deb: $out"
