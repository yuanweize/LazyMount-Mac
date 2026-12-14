#!/usr/bin/env bash
# Collect the exact SMB library sources, including SwiftPM's nested submodule.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/version.sh
checkout=.build/checkouts/AMSMB2
dest=.build/dist
mkdir -p "$dest"
work="$(mktemp -d "$dest/sources.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
collect() {
    test "$(git -C "$1" rev-parse HEAD)" = "$2"
    test -z "$(git -C "$1" status --porcelain --untracked-files=no)"
    git -C "$1" archive --prefix="$3/" "$2" | tar -xf - -C "$work"
}
collect "$checkout" 8d8e19ebeaf71cca1f66b3689034b58ba333c44f AMSMB2
collect "$checkout/Dependencies/libsmb2" aedafb2c8742c83188e27841e270fdaad6035d41 AMSMB2/Dependencies/libsmb2
COPYFILE_DISABLE=1 tar -czf "$dest/LazyMount-$LAZYMOUNT_VERSION-SMB-sources.tar.gz" -C "$work" AMSMB2
