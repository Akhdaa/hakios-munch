#!/bin/bash
# Sign a kit's SHA256SUMS so a downloader can tell the kit is the maintainer's: OpenSSH's own signatures
# (ssh-keygen -Y), which Windows 10/11 ships, so checking needs nothing extra.
#
#   tools/sign-kit.sh KEY SUMS          sign: KEY is your private ed25519 key (ssh-keygen -t ed25519 -f KEY),
#                                       writes SUMS.sig beside SUMS
#   tools/sign-kit.sh --verify SUMS     check SUMS.sig against devices/munch/kit/allowed_signers
#
# The private key never goes into the repository or a kit; only its public half, as one line of
# devices/munch/kit/allowed_signers ("munch-kit ssh-ed25519 AAAA..."), does.
set -euo pipefail
NS=munch-kit
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SIGNERS=$ROOT/devices/munch/kit/allowed_signers
if [ "${1:-}" = --verify ]; then
	sums=${2:?usage: sign-kit.sh --verify SUMS}
	[ -s "$SIGNERS" ] && grep -q '^munch-kit ' "$SIGNERS" || { echo "sign-kit.sh: no key in $SIGNERS" >&2; exit 1; }
	ssh-keygen -Y verify -f "$SIGNERS" -I munch-kit -n "$NS" -s "$sums.sig" < "$sums"
	exit
fi
key=${1:?usage: sign-kit.sh KEY SUMS}
sums=${2:?usage: sign-kit.sh KEY SUMS}
[ -f "$key" ] || { echo "sign-kit.sh: no key $key" >&2; exit 1; }
rm -f "$sums.sig"
ssh-keygen -Y sign -f "$key" -n "$NS" "$sums"
echo "sign-kit.sh: $sums.sig"
