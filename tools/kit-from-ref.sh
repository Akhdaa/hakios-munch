#!/bin/bash
# Adapted from Sucharek233's fork (commit cacaf45); the userland flags are kit 1.4's.
# Build and package in a new worktree; leave the worktree and zip for inspection.
set -euo pipefail
if [[ $# != 3 ]]; then
    echo "usage: tools/kit-from-ref.sh TAG-OR-COMMIT NEW-WORKTREE PREPARE-INPUTS" >&2
    exit 2
fi
repo=$(git rev-parse --show-toplevel)
commit=$(git -C "$repo" rev-parse --verify --end-of-options "$1^{commit}")
version=$(git -C "$repo" describe --tags --always --long --abbrev=8 "$commit")
[[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || { echo "Unsupported kit name: $version" >&2; exit 1; }
work=$(realpath -m "$2")
prepare=$(realpath -e "$3")
packager=$(realpath -e "${KIT_PACKAGER:-$repo/tools/make-kit.sh}")
[[ ! -e "$work" && -x "$prepare" ]] || { echo "Need a new directory and executable input setup script" >&2; exit 1; }
git -C "$repo" worktree add --detach "$work" "$commit"
cd "$work"
export XNU_SRC="$work/xnu-src/xnu-8796.121.2"
export HAKIOS_VERSION_SUFFIX="-$version"
"$prepare"
make munch_defconfig DEVICE=munch
make kernel DEVICE=munch
source ./xnu-env.sh
command -v ld64 >/dev/null || { echo "Missing kernel linker ld64" >&2; exit 1; }
bash tools/mk-mesa-metal.sh --seed-tool
env -u JOBS -u PREBUILT HAKIOS_DEVICE=munch MUNCH_BT_AUDIO=1 GL=1 METAL=1 REST=1 GNSS=1 WIFI_AUTOJOIN=1 WEATHER=1 \
    MUNCH_COMMCENTER=1 MUNCH_DATA=1 MUNCH_SMS=1 MUNCH_VOICE=1 INCLUDE_WIFI_NETWORK=0 \
    bash userland/build.sh
[[ "$(git rev-parse HEAD)" == "$commit" ]] && git diff --quiet HEAD -- || {
    echo "Selected source changed during setup or build" >&2
    exit 1
}
# The maintainer-only script resolves its build inputs relative to its own location.
if [[ ! -e tools/make-kit.sh ]]; then
    install -m 755 "$packager" tools/make-kit.sh
fi
bash tools/make-kit.sh "$version" "$work"
