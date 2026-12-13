#!/usr/bin/env bash
# Build local Apple ID (mbedTLS + apple-auth) and sapd (ipatool + Unicorn + Apple SAP assets)
# dependencies on Linux/WSL without requiring root. Nothing fetched or built here is committed.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
LOCAL_OPT=${LOCAL_OPT:-"$HOME/.local/opt"}
LOCAL_BIN=${LOCAL_BIN:-"$HOME/.local/bin"}
THEOS_DIR=${THEOS:-"$HOME/theos"}
SDK=${SDK:-"$THEOS_DIR/sdks/iPhoneOS16.5.sdk"}
LD64=${LD64:-"$THEOS_DIR/toolchain/linux/iphone/bin/ld"}
SAPD_DIR=${SAPD_DIR:-"$HOME/hakios-build/sapd"}
GO_VER=${GO_VER:-1.27.5}
CMAKE_VER=${CMAKE_VER:-3.31.6}
NINJA_VER=${NINJA_VER:-1.12.1}
REBUILD=0

usage() {
	cat <<EOF
Usage: bash tools/appleid/setup.sh [--rebuild] [--help]

Prepares the local host build dependencies for APPLEID=1 and sapd:
  1. Installs Go >= 1.25, CMake, Ninja, and a pkg-config shim into ~/.local if missing (Linux x86_64).
  2. Runs tools/mk-appleid-deps.sh (mbedTLS + apple-auth).
  3. Runs tools/sapd/build-ios.sh into \$SAPD_DIR (default: $HOME/hakios-build/sapd).

Options:
  --rebuild   Rebuild appleid deps and sapd-ios even if outputs already exist.
  --help      Show this message.

Environment overrides:
  THEOS, SDK, LD64, SAPD_DIR, GO_VER, CMAKE_VER, NINJA_VER, JOBS
EOF
}

for arg in "$@"; do
	case "$arg" in
		--rebuild) REBUILD=1 ;;
		-h|--help) usage; exit 0 ;;
		*) echo "setup.sh: unknown option: $arg" >&2; usage >&2; exit 2 ;;
	esac
done

mkdir -p "$LOCAL_OPT" "$LOCAL_BIN"
# Keep /usr/bin before Theos so host gcc finds Linux /usr/bin/ld while ldid is still on PATH.
export PATH="$LOCAL_BIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$THEOS_DIR/toolchain/linux/iphone/bin"

need_host_tool() {
	command -v "$1" >/dev/null 2>&1 || {
		echo "setup.sh: missing required tool '$1' on PATH" >&2
		exit 1
	}
}

for t in curl tar patch python3 clang clang++ llvm-ar llvm-ranlib llvm-install-name-tool ldid; do
	need_host_tool "$t"
done
[ -d "$SDK/System/Library/Frameworks" ] || { echo "setup.sh: missing iPhoneOS 16.5 SDK at $SDK" >&2; exit 1; }
[ -x "$LD64" ] || { echo "setup.sh: missing cctools ld64 at $LD64" >&2; exit 1; }

ARCH=$(uname -m)

go_ok() {
	command -v go >/dev/null 2>&1 || return 1
	local ver
	ver=$(go version 2>/dev/null | sed -n 's/.*go\([0-9]*\)\.\([0-9]*\).*/\1 \2/p')
	[ -n "$ver" ] || return 1
	local maj=${ver%% *} min=${ver#* }
	[ "$maj" -gt 1 ] || { [ "$maj" -eq 1 ] && [ "$min" -ge 25 ]; }
}

if ! go_ok; then
	[ "$ARCH" = x86_64 ] || { echo "setup.sh: install Go >= 1.25 for $ARCH manually" >&2; exit 1; }
	echo "[1/3] Installing Go $GO_VER into $LOCAL_OPT/go..."
	tmp=$(mktemp /tmp/go.XXXXXX.tar.gz)
	curl -fL "https://go.dev/dl/go${GO_VER}.linux-amd64.tar.gz" -o "$tmp"
	rm -rf "$LOCAL_OPT/go"
	tar -C "$LOCAL_OPT" -xzf "$tmp"
	rm -f "$tmp"
	ln -sf "$LOCAL_OPT/go/bin/go" "$LOCAL_BIN/go"
	ln -sf "$LOCAL_OPT/go/bin/gofmt" "$LOCAL_BIN/gofmt"
fi

if ! command -v cmake >/dev/null 2>&1; then
	[ "$ARCH" = x86_64 ] || { echo "setup.sh: install CMake for $ARCH manually" >&2; exit 1; }
	echo "[1/3] Installing CMake $CMAKE_VER into $LOCAL_OPT/cmake..."
	tmp=$(mktemp /tmp/cmake.XXXXXX.tar.gz)
	curl -fL "https://github.com/Kitware/CMake/releases/download/v${CMAKE_VER}/cmake-${CMAKE_VER}-linux-x86_64.tar.gz" -o "$tmp"
	rm -rf "$LOCAL_OPT/cmake"
	mkdir -p "$LOCAL_OPT/cmake"
	tar -C "$LOCAL_OPT/cmake" --strip-components=1 -xzf "$tmp"
	rm -f "$tmp"
	ln -sf "$LOCAL_OPT/cmake/bin/cmake" "$LOCAL_BIN/cmake"
fi

if ! command -v ninja >/dev/null 2>&1; then
	[ "$ARCH" = x86_64 ] || { echo "setup.sh: install Ninja for $ARCH manually" >&2; exit 1; }
	echo "[1/3] Installing Ninja $NINJA_VER into $LOCAL_OPT/ninja..."
	tmp=$(mktemp /tmp/ninja.XXXXXX.zip)
	curl -fL "https://github.com/ninja-build/ninja/releases/download/v${NINJA_VER}/ninja-linux.zip" -o "$tmp"
	rm -rf "$LOCAL_OPT/ninja"
	mkdir -p "$LOCAL_OPT/ninja"
	python3 -m zipfile -e "$tmp" "$LOCAL_OPT/ninja"
	chmod +x "$LOCAL_OPT/ninja/ninja"
	rm -f "$tmp"
	ln -sf "$LOCAL_OPT/ninja/ninja" "$LOCAL_BIN/ninja"
fi

if ! command -v pkg-config >/dev/null 2>&1 && ! command -v pkgconf >/dev/null 2>&1; then
	echo "[1/3] Installing minimal pkg-config shim into $LOCAL_BIN/pkg-config..."
	cat > "$LOCAL_BIN/pkg-config" <<'EOF'
#!/bin/sh
case "$1" in
    --version) echo 0.29.2; exit 0 ;;
esac
exit 1
EOF
	chmod +x "$LOCAL_BIN/pkg-config"
fi

echo "[1/3] Host tools ready: $(go version | cut -d' ' -f3), $(cmake --version | head -n1), ninja $(ninja --version)"

AID="$ROOT/xnu-deps/build/appleid"
if [ "$REBUILD" = 1 ] || [ ! -f "$AID/prefix/lib/libapple_auth.a" ]; then
	echo "[2/3] Building Apple ID static dependencies (mbedTLS + apple-auth)..."
	(cd "$ROOT" && bash tools/mk-appleid-deps.sh)
else
	echo "[2/3] Apple ID static dependencies already present at $AID (use --rebuild to force)"
fi

if [ "$REBUILD" = 1 ] || [ ! -x "$SAPD_DIR/sapd-ios" ] || [ ! -f "$SAPD_DIR/sap-cache/apple-assets-v2/CoreFP" ]; then
	echo "[3/3] Building sapd-ios and fetching Apple SAP assets into $SAPD_DIR..."
	rm -rf "$SAPD_DIR"
	SDK="$SDK" LD64="$LD64" "$ROOT/tools/sapd/build-ios.sh" "$SAPD_DIR"
else
	echo "[3/3] sapd-ios and SAP assets already present at $SAPD_DIR (use --rebuild to force)"
fi

echo ""
echo "Setup complete:"
echo "  apple-auth : $AID/prefix/lib/libapple_auth.a"
echo "  sapd-ios   : $SAPD_DIR/sapd-ios"
echo "  sap-cache  : $SAPD_DIR/sap-cache/apple-assets-v2"
echo ""
echo "Next, build userland with APPLEID=1 (SAPD_DIR is auto-detected from $SAPD_DIR):"
echo "  cd \"$ROOT/userland\" && env HAKIOS_DEVICE=munch GL=1 REST=1 METAL=1 APPLEID=1 bash build.sh"
