#!/usr/bin/env bash
# Usage: bash tests/sancta-soul-mirror-cleanup.sh [cleanup-command ...]
# Put GNU coreutils on PATH for the production helper.
set -euo pipefail

if (( $# == 0 )); then
  set -- bash "$(dirname "$0")/../modules/services/sancta-soul-mirror-cleanup.sh"
fi

vault=$(mktemp -d)
trap 'rm -rf -- "$vault"' EXIT
stale=sancta-soul-2026-10-18.tar.gz.age.tmp
kept=sancta-soul-2026-11-08.tar.gz.age.tmp
fresh=sancta-soul-2026-11-09.tar.gz.age.tmp
first=sancta-soul-2026-11-15.tar.gz.age
second=sancta-soul-2026-11-22.tar.gz.age
other=sancta-soul-2026-11-15.tar.gz.age.bak
wrong_date=sancta-soul-2026-1-08.tar.gz.age.tmp
link=sancta-soul-2026-11-29.tar.gz.age.tmp
subdir=sancta-soul-2026-11-01.tar.gz.age.tmp

printf partial > "$vault/$stale"
printf kept-partial > "$vault/$kept"
printf in-progress > "$vault/$fresh"
printf first > "$vault/$first"
printf second > "$vault/$second"
printf other > "$vault/$other"
printf wrong_date > "$vault/$wrong_date"
ln -s "$first" "$vault/$link"
mkdir "$vault/$subdir"
printf nested > "$vault/$subdir/$stale"
touch -h -d '2 days ago' -- "$vault/$stale" "$vault/$kept" "$vault/$first" "$vault/$second" \
  "$vault/$other" "$vault/$wrong_date" "$vault/$link" "$vault/$subdir" \
  "$vault/$subdir/$stale"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_content() {
  [[ -f "$vault/$1" && ! -L "$vault/$1" && $(cat "$vault/$1") == "$2" ]] ||
    fail "expected $1 to remain a regular file with its original content"
}

log=$("$@" "$vault")
[[ ! -e "$vault/$stale" && ! -L "$vault/$stale" ]] ||
  fail "stale regular tmp survived: $stale"
assert_content "$kept" kept-partial
assert_content "$fresh" in-progress
assert_content "$first" first
assert_content "$second" second
assert_content "$other" other
assert_content "$wrong_date" wrong_date
[[ -L "$vault/$link" && $(readlink "$vault/$link") == "$first" ]] ||
  fail "matching symlink changed: $link"
[[ -d "$vault/$subdir" && ! -L "$vault/$subdir" ]] ||
  fail "matching subdirectory changed: $subdir"
assert_content "$subdir/$stale" nested
expected_log="Removed stale soul-mirror tmp: $stale (7 bytes)
Kept soul-mirror tmp pending owner decision: $kept"
[[ $log == "$expected_log" ]] ||
  fail "unexpected cleanup log: $log"
printf '%s\n' "$log"
printf 'PASS: only the stale top-level regular tmp was removed\n'
