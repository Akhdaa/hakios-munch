#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Ported from tiann/iauth 88c16e9b (fetch_deps.sh + build_deps.sh), adapted for Linux/WSL xnu-clang iOS 16.5 arm64.
# Builds Unicorn 2.1.1 ARM64 (GPL-2.0-or-later, strict W^X mprotect) and WindySha/iOSStore NAC subset (MIT)
# into $APPLEID_DEPS/prefix/lib/{libunicorn_arm64.a,libipa_nac_ios.a} for userland/build.sh APPLEID=1.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
D=${APPLEID_DEPS:-$ROOT/xnu-deps/build/appleid}
THEOS_DIR=${THEOS:-$HOME/theos}
SDK="$THEOS_DIR/sdks/iPhoneOS16.5.sdk"
LD64=""
for cand in "$ROOT/xnu-deps/host/bin/ld64" "$THEOS_DIR/toolchain/linux/iphone/bin/ld" "$(command -v ld64.lld 2>/dev/null || true)"; do
	if [ -x "$cand" ]; then LD64="$cand"; break; fi
done
[ -n "$LD64" ] || { echo "mk-nacd-deps.sh: no Mach-O ld64/ld64.lld found" >&2; exit 1; }
LIBTOOL=$(command -v llvm-libtool-darwin || command -v "$THEOS_DIR/toolchain/linux/iphone/bin/libtool" || command -v libtool || true)
[ -n "$LIBTOOL" ] || { echo "mk-nacd-deps.sh: no libtool/llvm-libtool-darwin found" >&2; exit 1; }
CC=$(command -v clang)
CXX=$(command -v clang++)
AR=$(command -v llvm-ar || command -v ar)
JOBS=$(nproc 2>/dev/null || echo 4)
P="$D/prefix"
mkdir -p "$D" "$P/lib" "$P/include" "$D/obj/ipa_nac"
cd "$D"

IOSSTORE_SHA="9883225cbacb7af257477d009eaa2ef1dda2abba"
UNICORN_SHA="d568885d64c89db5b9a722f0c1bef05aa92f84ca"

fetch_sha() {
	local dst="$1" url="$2" sha="$3"
	if [ -d "$dst/.git" ] && [ "$(git -C "$dst" rev-parse HEAD 2>/dev/null || true)" = "$sha" ]; then
		return 0
	fi
	rm -rf "$dst"
	mkdir -p "$dst"
	git -C "$dst" init -q
	git -C "$dst" remote add origin "$url"
	git -C "$dst" fetch -q --depth 1 origin "$sha"
	git -C "$dst" checkout -q FETCH_HEAD
}

fetch_sha "$D/iOSStore" "https://github.com/WindySha/iOSStore.git" "$IOSSTORE_SHA"
fetch_sha "$D/unicorn-2.1.1" "https://github.com/unicorn-engine/unicorn.git" "$UNICORN_SHA"

if [ ! -f "$P/lib/libunicorn_arm64.a" ]; then
	echo "mk-nacd-deps.sh: building Unicorn 2.1.1 ARM64 (strict W^X)..."
	python3 - "$D/unicorn-2.1.1" "$P" "$SDK" "$CC" "$LD64" "$LIBTOOL" "$AR" "$JOBS" <<'PY'
import os, shutil, stat, subprocess, sys, tempfile
from pathlib import Path

src_orig, prefix, sdk, cc_bin, ld64_bin, libtool_bin, ar_bin, jobs = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7], sys.argv[8]

def replace_once(path, old, new, label):
    txt = path.read_text(encoding="utf-8")
    if txt.count(old) != 1:
        raise SystemExit(f"Expected 1 match for {label} in {path}, got {txt.count(old)}")
    path.write_text(txt.replace(old, new, 1), encoding="utf-8")

with tempfile.TemporaryDirectory(prefix="unicorn-ios-arm64-", dir=str(prefix.parent)) as td:
    work = Path(td)
    src = work / "src"
    bld = work / "bld"
    shutil.copytree(src_orig, src, ignore=shutil.ignore_patterns(".git"))

    replace_once(
        src / "qemu/include/qemu/osdep.h",
        "#if defined(__APPLE__) && defined(HAVE_PTHREAD_JIT_PROTECT) && (defined(__arm__) || defined(__aarch64__))\n"
        "#define USE_MAP_JIT\n"
        "#endif",
        "#if 0 /* iOS arm64 strict W^X */\n"
        "#define USE_MAP_JIT\n"
        "#endif",
        "osdep.h USE_MAP_JIT",
    )
    ta = src / "qemu/accel/tcg/translate-all.c"
    replace_once(ta, "#define DEFAULT_CODE_GEN_BUFFER_SIZE_1 (1 * GiB)",
                 "#define DEFAULT_CODE_GEN_BUFFER_SIZE_1 (32 * MiB)", "code_gen_buf_size")
    replace_once(ta,
                 "    int prot = PROT_WRITE | PROT_READ | PROT_EXEC;\n"
                 "    int flags = MAP_PRIVATE | MAP_ANONYMOUS;",
                 "    int prot = PROT_WRITE | PROT_READ;\n"
                 "    int flags = MAP_PRIVATE | MAP_ANONYMOUS;", "alloc prot")
    replace_once(ta,
                 "#ifdef HAVE_PTHREAD_JIT_PROTECT\n"
                 "    tb_exec_unlock(cpu->uc);\n"
                 "#endif",
                 "    tb_exec_unlock(cpu->uc);", "tb_gen_code unlock")
    replace_once(ta,
                 "#if defined(__APPLE__) && defined(HAVE_PTHREAD_JIT_PROTECT) && defined(HAVE_SPRR) && (defined(__arm__) || defined(__aarch64__))\n"
                 "static bool tb_exec_is_locked(struct uc_struct *uc)\n"
                 "{\n"
                 "    return uc->current_executable;\n"
                 "}\n"
                 "\n"
                 "static void tb_exec_change(struct uc_struct *uc, bool executable)\n"
                 "{\n"
                 "    assert(uc->current_executable == thread_executable());\n"
                 "    if (uc->current_executable != executable) {\n"
                 "        jit_write_protect(executable);\n"
                 "        uc->current_executable = executable;\n"
                 "        assert(\n"
                 "            executable == thread_executable()\n"
                 "        );\n"
                 "    }\n"
                 "}\n"
                 "#else /* not needed on non-Darwin platforms */",
                 "#if defined(__APPLE__) && (defined(__arm__) || defined(__aarch64__))\n"
                 "static bool tb_exec_is_locked(struct uc_struct *uc)\n"
                 "{\n"
                 "    return uc->current_executable;\n"
                 "}\n"
                 "\n"
                 "static void tb_exec_change(struct uc_struct *uc, bool executable)\n"
                 "{\n"
                 "    if (!uc || !uc->tcg_ctx || !uc->tcg_ctx->initial_buffer || !uc->tcg_ctx->initial_buffer_size) {\n"
                 "        return;\n"
                 "    }\n"
                 "    if (uc->current_executable != executable) {\n"
                 "        int prot = executable ? (PROT_READ | PROT_EXEC) : (PROT_READ | PROT_WRITE);\n"
                 "        if (mprotect(uc->tcg_ctx->initial_buffer, uc->tcg_ctx->initial_buffer_size, prot) == 0) {\n"
                 "            uc->current_executable = executable;\n"
                 "        }\n"
                 "    }\n"
                 "}\n"
                 "#else /* not needed on non-Darwin platforms */",
                 "tb_exec_change")
    replace_once(
        src / "qemu/accel/tcg/cpu-exec.c",
        "    /* See if we can patch the calling TB. */\n"
        "    if (last_tb) {\n"
        "        tb_add_jump(last_tb, tb_exit, tb);\n"
        "    }",
        "    /* See if we can patch the calling TB. */\n"
        "    if (last_tb) {\n"
        "        tb_exec_unlock(cpu->uc);\n"
        "        tb_add_jump(last_tb, tb_exit, tb);\n"
        "    }",
        "cpu-exec.c tb_add_jump unlock",
    )

    wrapper = work / "ios-arm64-clang"
    wrapper.write_text(
        f"#!/bin/sh\nset -e\nout=\"\"\nskip=0\n"
        "for a in \"$@\"; do\n"
        "  if [ \"$skip\" = 1 ]; then skip=0; continue; fi\n"
        "  case \"$a\" in -m64|-mcx16) continue;; -arch) skip=1; continue;; esac\n"
        "  esc=$(printf \"%s\" \"$a\" | sed \"s/'/'\\\\\\\\''/g\")\n"
        "  out=\"$out '$esc'\"\n"
        "done\n"
        f"eval \"exec {cc_bin} -target arm64-apple-ios16.5 -isysroot '{sdk}' --ld-path='{ld64_bin}' -w $out\"\n",
        encoding="utf-8",
    )
    wrapper.chmod(wrapper.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    gen = ["-G", "Ninja"] if shutil.which("ninja") else []
    subprocess.run([
        "cmake", "-S", str(src), "-B", str(bld), *gen,
        "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_SYSTEM_NAME=iOS",
        "-DCMAKE_SYSTEM_PROCESSOR=arm64",
        "-DCMAKE_OSX_ARCHITECTURES=arm64",
        f"-DCMAKE_OSX_SYSROOT={sdk}",
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=16.5",
        f"-DCMAKE_C_COMPILER={wrapper}",
        f"-DCMAKE_AR={ar_bin}",
        f"-Dlib_tool={libtool_bin}",
        "-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY",
        "-DBUILD_SHARED_LIBS=OFF",
        "-DUNICORN_BUILD_TESTS=OFF",
        "-DUNICORN_INSTALL=OFF",
        "-DUNICORN_ARCH=aarch64",
    ], check=True)

    cfg_h = bld / "config-host.h"
    cfg_txt = cfg_h.read_text(encoding="utf-8")
    if "HOST_AARCH64" not in cfg_txt:
        cfg_h.write_text(cfg_txt + "\n#define HOST_AARCH64 1\n", encoding="utf-8")

    subprocess.run(["cmake", "--build", str(bld), "--parallel", jobs], check=True)

    mri = work / "merge.mri"
    out_lib = prefix / "lib/libunicorn_arm64.a"
    mri.write_text(
        f"CREATE {out_lib}\n"
        f"ADDLIB {bld / 'libunicorn-static.a'}\n"
        f"ADDLIB {bld / 'libunicorn-common.a'}\n"
        f"ADDLIB {bld / 'libaarch64-softmmu.a'}\n"
        "SAVE\nEND\n",
        encoding="utf-8",
    )
    subprocess.run([ar_bin, "-M"], stdin=mri.open("r"), check=True)
    inc_dst = prefix / "include/unicorn"
    if inc_dst.exists():
        shutil.rmtree(inc_dst)
    shutil.copytree(src / "include/unicorn", inc_dst)
PY
fi

if [ ! -f "$P/lib/libipa_nac_ios.a" ]; then
	echo "mk-nacd-deps.sh: building iOSStore NAC subset (arm64 iOS 16.5)..."
	IPA_CPP="$D/iOSStore/app/src/main/cpp"
	IPA_CXXFLAGS="-target arm64-apple-ios16.5 -isysroot $SDK -std=c++20 -O2 -fPIC -Wall -Wextra -Wno-unused-parameter -Wno-missing-field-initializers -I$IPA_CPP -isystem $P/include"
	IPA_SRCS="core/bytes.cpp core/compress.cpp core/crypto.cpp core/crypto_aes.cpp core/crypto_p256.cpp core/crypto_rsa.cpp core/der.cpp core/error.cpp core/fmt.cpp core/fs.cpp core/http.cpp core/io.cpp core/json.cpp core/log.cpp core/operation.cpp core/strings.cpp core/timeutil.cpp core/url.cpp core/zip.cpp emu/unicorn_engine.cpp assets/apfs.cpp assets/decmpfs.cpp assets/dyld_cache.cpp assets/dyld_export.cpp assets/lzbitmap.cpp assets/lzfse.cpp assets/sap_aea.cpp assets/sap_archive.cpp assets/sap_remote.cpp assets/sap_system_os.cpp sap/arm64_compat.cpp sap/machfixups.cpp sap/machimage.cpp sap/sap_images.cpp sap/sap_machine.cpp sap/sap_prelinked.cpp sap/sap_shims.cpp sap/sap_util.cpp"
	IPA_OBJS=""
	for rel in $IPA_SRCS; do
		flat=$(echo "$rel" | tr '/' '_')
		obj="$D/obj/ipa_nac/${flat%.cpp}.o"
		IPA_OBJS="$IPA_OBJS $obj"
		if [ ! -f "$obj" ]; then
			"$CXX" $IPA_CXXFLAGS -c "$IPA_CPP/$rel" -o "$obj"
		fi
	done
	rm -f "$P/lib/libipa_nac_ios.a"
	"$AR" rcs "$P/lib/libipa_nac_ios.a" $IPA_OBJS
fi
echo "mk-nacd-deps.sh: $P/lib/libunicorn_arm64.a and libipa_nac_ios.a ready"
