#!/bin/bash
# Based on xiongnemo/hakios-alioth 678f84d1 sysimage/fetch.sh
# Extract 20F66 with the same selection, manifests and layout as a local IPSW.
set -e
exec bash "$(dirname "$0")/unpack.sh" --apple-cdn
