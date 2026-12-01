#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
shopt -u nocaseglob
shopt -s nullglob

vault=$1
while [[ $vault == */ && $vault != / ]]; do
  vault=${vault%/}
done
if [[ -L "$vault" || ! -d "$vault" ]]; then
  printf 'ERROR: expected a real soul-mirror vault directory: %s\n' "$vault" >&2
  exit 1
fi

# A direct-child glob limits the sweep to the vault's top level.
for tmp in "$vault"/sancta-soul-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].tar.gz.age.tmp; do
  [[ ! -L "$tmp" && -f "$tmp" ]] || continue
  size=$(stat -c %s -- "$tmp")
  rm -- "$tmp"
  printf 'Removed stale soul-mirror tmp: %s (%s bytes)\n' "${tmp##*/}" "$size"
done
