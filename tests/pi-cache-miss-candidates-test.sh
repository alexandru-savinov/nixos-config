#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/pi-cache-miss.sh
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/pi-cache-miss.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

kernel=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux_rpi-bcm2712-6.12.1.drv
firmware=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-raspberrypi-firmware-1.0.drv
dtbs=/nix/store/cccccccccccccccccccccccccccccccc-rpi-dtbs-6.12.1.drv

# All outputs are already present locally, so the dry-run list is empty.
: >"$work/will-be-built"
test -z "$(select_candidates "$work/will-be-built")"

cat >"$work/closure" <<EOF
/nix/store/dddddddddddddddddddddddddddddddd-nixos-system-rpi5.drv
$kernel
/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-linux_rpi-bcm2712-6.12.1-modules.drv
$firmware
/nix/store/ffffffffffffffffffffffffffffffff-raspberrypi-firmware-1.0-zstd.drv
$dtbs
/nix/store/gggggggggggggggggggggggggggggggg-initrd-rpi-dtbs.drv
/nix/store/hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh-rpi-dtbs-6.12.1
EOF

select_candidates "$work/closure" >"$work/candidates"
printf '%s\n' "$kernel" "$firmware" "$dtbs" >"$work/expected"
diff -u "$work/expected" "$work/candidates"
echo 'Pi cache candidates test passed'
