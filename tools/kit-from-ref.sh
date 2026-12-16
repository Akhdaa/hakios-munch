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
# Older revisions get the packager from the invoking checkout.
if [[ ! -e tools/make-kit.sh ]]; then
    install -m 755 "$packager" tools/make-kit.sh
    if [[ ! -e tools/kit-efs-check.py && -f "$repo/tools/kit-efs-check.py" ]]; then
        install -m 755 "$repo/tools/kit-efs-check.py" tools/kit-efs-check.py
    fi
fi
builder=devices/munch/kit/build-kit.sh
[[ -f "$builder" ]] || builder="$repo/$builder"
KIT_PREPARED_REF="$commit" METAL=1 bash "$builder" build/kit "$version"
