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

# Only sancta and root can change entries in the mode-0700 vault. They can
# already overwrite or delete archives directly. If a symlink is swapped in,
# rm unlinks the symlink itself and leaves its target untouched.
# Keep matching files with an mtime less than 24 hours old for active copies.
cutoff=$(date -d '24 hours ago' +%s)
for tmp in "$vault"/sancta-soul-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].tar.gz.age.tmp; do
  [[ ! -L "$tmp" && -f "$tmp" ]] || continue
  metadata=$(stat -c '%Y %s' -- "$tmp")
  read -r mtime size <<< "$metadata"
  # Require a strictly older second because stat rounds down to whole seconds.
  (( mtime < cutoff )) || continue
  # Keep this file pending the owner's decision after a restore test.
  if [ "${tmp##*/}" = "sancta-soul-2026-11-08.tar.gz.age.tmp" ]; then
    printf 'Kept soul-mirror tmp pending owner decision: %s\n' "${tmp##*/}"
    continue
  fi
  rm -- "$tmp"
  printf 'Removed stale soul-mirror tmp: %s (%s bytes)\n' "${tmp##*/}" "$size"
done
