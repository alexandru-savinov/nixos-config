#!/usr/bin/env bash
#
# Plan which derivations a Raspberry Pi would build, using only the selected
# store and the substituters in the host's nix.settings.
#
# Usage:
#   scripts/pi-cache-miss.sh [--mode fresh|target] [--flake REF]
#                            [--markdown FILE] [--github-output FILE] [HOST...]
#   HOST defaults to the rpi5 and rpi5-full flake configurations.
#   fresh (default) starts with an empty store and probes the host's caches.
#   target also checks the Pi's store over read-only SSH. Both rpi5 configs
#   use the rpi5 SSH host.
#
# Nix evaluation and derivation show supply metadata. The planner visits a
# derivation's build inputs only when a wanted output is missing. It uses the
# Pi kernel/firmware/DTB name patterns to classify planned builds. The full
# derivation closure is used for the kernel and firmware name-drift checks.
#
# Requires Python 3, Nix and curl (plus ssh in target mode).
# Env:
#   PI_CACHE_NIX_WRAP       optional command prefix for Nix calls
#   PI_CACHE_NARINFO_PROBE  optional executable taking PATH SUBSTITUTER, printing
#                           an HTTP status (nonzero exit means unknown)
#   PI_CACHE_TARGET_QUERY   optional executable taking HOST PATH..., printing the
#                           invalid paths, one per line (nonzero means unknown)
# Exit:
#   0 = OK, 1 = MISS (heavy build planned), 2 = INCOMPLETE or usage error.
#   GitHub outputs miss and failed correspond to MISS and INCOMPLETE.
set -eu
exec python3 "$(dirname "$0")/pi-cache-planner.py" "$@"
