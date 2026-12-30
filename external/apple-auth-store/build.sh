#!/bin/bash
# external/apple-auth-store/build.sh: UniXNU/AppleAuthStore userland components built on Linux for ios/arm64e
# into $OBJ (picked up by darwin/userland/root26-darwin.sh):
#   $OBJ/libunixnu_apple_auth_store.dylib  unified Apple ID / iCloud / APNs / Activation / Keychain / App Store /
#                                          FairPlay / installd / passd / nehelper DYLD_INTERPOSE library
#   $OBJ/unixnu-anisetted                  local 127.0.0.1:6969 ADI/Anisette + FairPlay decryptor/watcher daemon
#
# Sources (fetched at pinned commits/hashes):
#   - https://github.com/UniXNU/AppleAuthStore at 6721554e9f47249c95f2895f1f7b8e636168aee5 (+ onyx-ios-hyper.patch)
#   - https://github.com/apple-auth/apple-auth at v0.1.3 (98c862f7bebc8283a9b87f1578e703f0765dc81d) + apple-auth-store-v1-md.patch
#   - Mbed-TLS v3.6.2 release tarball (8b54fb9bcf4d5a7078028e0520acddefb7900b3e66fec7f7175bb5b7d85ccdca)
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../lib.sh
source "$HERE/../lib.sh"
ext_need sdk ldid git curl
[ -x "$DARWIN_LD" ] || ext_die "no ld64 at $DARWIN_LD (theos' toolchain, or DARWIN_LD=FILE)"

EXT=${APPLE_AUTH_STORE_EXT:-$IOS_REPO/build/external}
W=$EXT/apple-auth-store
RW=$EXT/redwood
mkdir -p "$W" "$OBJ"
AR=$LLVM/llvm-ar

AAS_REV=6721554e9f47249c95f2895f1f7b8e636168aee5
AA_REV=98c862f7bebc8283a9b87f1578e703f0765dc81d
MB_VER=3.6.2
MB_SHA=8b54fb9bcf4d5a7078028e0520acddefb7900b3e66fec7f7175bb5b7d85ccdca

# --- sources ---------------------------------------------------------------
AAS=$W/AppleAuthStore
ext_git https://github.com/UniXNU/AppleAuthStore.git "$AAS_REV" "$AAS" "$HERE/onyx-ios-hyper.patch"

CC="xnu-clang -arch arm64e -isysroot $SDK -mios-version-min=16.0 --ld-path=$DARWIN_LD -Os"
CXX="xnu-clang++ -arch arm64e -isysroot $SDK -mios-version-min=16.0 --ld-path=$DARWIN_LD -Os -DNDEBUG"

# --- static deps: Mbed-TLS 3.6.2 + apple-auth v0.1.3 (+ store-v1-md.patch) -
# Reuse identical arm64e static archives from build/external/redwood if already built; otherwise build them here.
if [ -f "$RW/libapple_auth_arm64e.a" ] && [ -f "$RW/libmbed_arm64e.a" ] && \
   [ -d "$RW/apple-auth/include/apple_auth" ] && [ -d "$RW/mbedtls/include/mbedtls" ]; then
	AA_LIB=$RW/libapple_auth_arm64e.a
	MB_LIB=$RW/libmbed_arm64e.a
	AA_INC=$RW/apple-auth/include
	MB_INC=$RW/mbedtls/include
	echo "  reusing static deps from $RW"
else
	AA=$W/apple-auth
	ext_git https://github.com/apple-auth/apple-auth.git "$AA_REV" "$AA" "$AAS/anisetted/apple-auth-store-v1-md.patch"
	MB_TB=$W/mbedtls-$MB_VER.tar.bz2
	ext_file "https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-$MB_VER/mbedtls-$MB_VER.tar.bz2" "$MB_SHA" "$MB_TB"
	MB=$W/mbedtls
	if [ ! -f "$MB/.unpacked" ]; then
		rm -rf "$MB"; mkdir -p "$MB"
		tar -xjf "$MB_TB" -C "$MB" --strip-components=1
		: > "$MB/.unpacked"
	fi

	MBOBJ=$W/mbedtls-obj; rm -rf "$MBOBJ"; mkdir -p "$MBOBJ"
	for c in "$MB"/library/*.c; do
		$CC -I"$MB/include" -I"$MB/library" -c "$c" -o "$MBOBJ/$(basename "$c" .c).o"
	done
	"$AR" rcs "$W/libmbed_arm64e.a" "$MBOBJ"/*.o

	cat > "$AA/include/apple_auth/export.h" <<'EOF'
#ifndef APPLE_AUTH_EXPORT_H
#define APPLE_AUTH_EXPORT_H
#define APPLE_AUTH_EXPORT
#define APPLE_AUTH_NO_EXPORT
#define APPLE_AUTH_DEPRECATED
#define APPLE_AUTH_DEPRECATED_EXPORT
#define APPLE_AUTH_DEPRECATED_NO_EXPORT
#endif
EOF
	AA_SRCS="adi/core adi/key_derivation adi/file_key/mutation adi/state adi/otp adi/mac adi/android adi/parameters adi/provisioning adi/provisioning/mixer adi/provisioning/seed api/c_api crypto/crypto crypto/session_crypto crypto/srp sap/session sap/certificate store/core"
	AAOBJ=$W/apple-auth-obj; rm -rf "$AAOBJ"; mkdir -p "$AAOBJ"
	for s in $AA_SRCS; do
		$CXX -std=c++20 -fvisibility=hidden -fvisibility-inlines-hidden -DAPPLE_AUTH_STATIC_DEFINE \
			-I"$AA/include" -I"$AA/src" -I"$MB/include" \
			-c "$AA/src/$s.cpp" -o "$AAOBJ/$(echo "$s" | tr '/' '_').o"
	done
	"$AR" rcs "$W/libapple_auth_arm64e.a" "$AAOBJ"/*.o

	AA_LIB=$W/libapple_auth_arm64e.a
	MB_LIB=$W/libmbed_arm64e.a
	AA_INC=$AA/include
	MB_INC=$MB/include
fi

# --- 1. libunixnu_apple_auth_store.dylib -----------------------------------
cat > "$W/libMobileGestalt.tbd" <<'EOF'
--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-ios, arm64e-ios ]
install-name:    '/usr/lib/libMobileGestalt.dylib'
exports:
  - targets:         [ arm64-ios, arm64e-ios ]
    symbols:         [ _MGCopyAnswer, _MGGetBoolAnswer, _MGGetSInt32Answer, _MGGetSInt64Answer ]
...
EOF

$CXX -std=c++17 -fobjc-arc -fblocks -dynamiclib \
	-Wall -Wextra -Wno-unused-function -Wno-unused-variable -Wno-unused-parameter -Wno-deprecated-declarations \
	-install_name /darwin/lib/libunixnu_apple_auth_store.dylib \
	-I"$HERE/include" -I"$AAS/anisetted" \
	"$AAS/compat/AppleAuthStoreCompat.mm" "$W/libMobileGestalt.tbd" \
	-framework Foundation -framework Security -lobjc \
	-Wl,-dead_strip -Wl,-x -o "$OBJ/libunixnu_apple_auth_store.dylib"
pac_strip "$OBJ/libunixnu_apple_auth_store.dylib"
"$LDID" -Cadhoc -S "$OBJ/libunixnu_apple_auth_store.dylib"
echo "  libunixnu_apple_auth_store.dylib: $(stat -c %s "$OBJ/libunixnu_apple_auth_store.dylib") bytes"

# --- 2. unixnu-anisetted (unixnu_anisetted.mm + fpdec.c + apple-auth + Mbed-TLS) -
$CC -std=c11 -Wall -Wextra -Wno-unused-function -DUNIXNU_FPDEC_LIBRARY_ONLY \
	-I"$AAS/anisetted" -c "$AAS/anisetted/fpdec.c" -o "$W/fpdec.o"

$CXX -std=c++20 -fobjc-arc -fblocks -DAPPLE_AUTH_STATIC_DEFINE \
	-Wall -Wextra -Wno-unused-function -Wno-deprecated-declarations \
	-I"$AAS/anisetted" -I"$AA_INC" -I"$MB_INC" \
	"$AAS/anisetted/unixnu_anisetted.mm" "$W/fpdec.o" "$AA_LIB" "$MB_LIB" \
	-framework Foundation -framework Security -lobjc \
	-Wl,-dead_strip -Wl,-x -o "$OBJ/unixnu-anisetted"
pac_strip "$OBJ/unixnu-anisetted"
"$LDID" -Cadhoc -S"$AAS/anisetted/entitlements.plist" "$OBJ/unixnu-anisetted"
echo "  unixnu-anisetted: $(stat -c %s "$OBJ/unixnu-anisetted") bytes"
