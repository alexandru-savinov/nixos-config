#!/usr/bin/env bash
# Usage: bash tests/soul-mirror-pull.sh (rsync 3.x and GNU coreutils on PATH)
set -euo pipefail
export LC_ALL=C

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
first=sancta-soul-2026-11-01.tar.gz.age
stale=sancta-soul-2026-11-04.tar.gz.age.tmp
kept=sancta-soul-2026-11-08.tar.gz.age.tmp
last=sancta-soul-2026-11-15.tar.gz.age
active=sancta-soul-2026-11-22.tar.gz.age.tmp
wrong_date=sancta-soul-2026-1-08.tar.gz.age.tmp
exclude='--exclude=/sancta-soul-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].tar.gz.age.tmp'

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  cat "$log" >&2
  exit 1
}

run_pull() {
  local label=$1 expected=$2
  shift 2
  local src="$work/$label/source" dst="$work/$label/destination"
  local log="$work/$label/rsync.log" pid status=0
  mkdir -p "$src/nested" "$dst"
  dd if=/dev/zero of="$src/$first" bs=1024 count=512 2>/dev/null
  printf 'source staging file\n' > "$src/$stale"
  printf 'finished archive\n' > "$src/$last"
  printf 'active staging file\n' > "$src/$active"
  printf 'nested file\n' > "$src/nested/$stale"
  printf 'different date shape\n' > "$src/$wrong_date"
  printf 'preserved local staging file\n' > "$dst/$kept"

  # Build the full list first and throttle the first archive. Its destination
  # temp file signals that listing is complete and data transfer has begun.
  timeout 30s rsync -a --no-inc-recursive --bwlimit=128 "$@" "$src/" "$dst/" > "$log" 2>&1 &
  pid=$!
  until compgen -G "$dst/.$first.*" >/dev/null; do
    kill -0 "$pid" 2>/dev/null || fail 'rsync stopped before the first archive started transferring'
    sleep 0.02
  done
  rm -- "$src/$stale"
  wait "$pid" || status=$?
  [[ $status == "$expected" ]] || fail "$label returned $status, expected $expected"
  if [[ $expected == 24 ]]; then
    grep -F 'file has vanished:' "$log" | grep -F -- "$stale" >/dev/null || fail 'missing vanished staging-file diagnostic'
  else
    [[ ! -e "$dst/$active" ]] || fail 'active staging file was transferred'
  fi
  cmp "$src/$first" "$dst/$first"
  cmp "$src/$last" "$dst/$last"
  cmp "$src/nested/$stale" "$dst/nested/$stale"
  cmp "$src/$wrong_date" "$dst/$wrong_date"
  [[ $(cat "$dst/$kept") == 'preserved local staging file' ]] || fail 'local staging file changed'
  printf 'ok: %s exited %s, transferred finished archives and preserved the local staging file\n' "$label" "$status"
}

run_pull unfiltered 24
run_pull anchored-exclude 0 "$exclude"
