#!/usr/bin/env bash
# Write the first pin file for svc-game: exactly the pin the running system serves now.
# Runs once, as root on the host, BEFORE the system installation that brings svc-game-pin:
#   ssh root@<host> bash -s < scripts/svc-game-first-pin.sh
# It takes no arguments. The pin comes from the running unit, and the game file must match it.
# Run again it changes nothing, and it refuses if a different pin file exists.
set -euo pipefail
umask 077
pin_dir=${PIN_DIR:-/var/lib/svc-game-pin}
owner=${EXPECT_OWNER:-0}
die() { echo "first-pin: REFUSED: $*" >&2; exit 1; }

unit_env=$(systemctl show svc-game.service -p Environment --value)
value() { # the one NAME=value in the unit's environment
  local all
  all=$(tr ' ' '\n' <<< "$unit_env" | sed -n "s/^$1=//p")
  [ -n "$all" ] && [ "$(wc -l <<< "$all")" -eq 1 ] || die "the running svc-game.service has no single $1"
  printf '%s\n' "$all"
}
sha=$(value SHA); len=$(value LEN); dir=$(value DIR)
[[ "$sha" =~ ^[0-9a-f]{64}$ && "$len" =~ ^[1-9][0-9]{0,11}$ && "$dir" == /* ]] || die "the running unit's pin is not a sha256 and a length"
systemctl is-active --quiet svc-game.service || die "svc-game.service is not active"
game=$dir/$sha.html
[ -f "$game" ] && [ ! -L "$game" ] || die "the live game file is missing"
[ "$(stat -c '%u %a %s' -- "$game")" = "$owner 400 $len" ] || die "the live game file's owner, mode or length differs from the running pin"
[ "$(sha256sum -- "$game" | cut -d' ' -f1)" = "$sha" ] || die "the live game file's checksum differs from the running pin"

[ ! -L "$pin_dir" ] || die "the pin directory is a symlink"
[ -d "$pin_dir" ] || mkdir -m 0700 -- "$pin_dir"
[ "$(stat -c '%u %a' -- "$pin_dir")" = "$owner 700" ] || die "the pin directory is not root-owned 0700"
want="{\"sha256\":\"$sha\",\"length\":$len}"
current=$pin_dir/current.json
if [ -e "$current" ] || [ -L "$current" ]; then
  [ ! -L "$current" ] && [ "$(cat -- "$current")" = "$want" ] || die "a different pin file exists"
  echo "first-pin: already written, $sha ($len bytes)"
  exit 0
fi
# The log line first: a pin without its line would look like somebody else's.
line="{\"time\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"action\":\"first-pin\",\"old\":\"\",\"new\":\"$sha\",\"game_commit\":\"\",\"record_commit\":\"\",\"result\":\"matches the running system\"}"
# Only an interrupted run of this script may have left a log.
if [ -s "$pin_dir/log.jsonl" ] && grep -qv '"action":"first-pin"' "$pin_dir/log.jsonl"; then
  die "a release log exists without a pin file"
fi
new=$(mktemp "$pin_dir/.new.XXXXXXXX")
trap 'rm -f -- "$new"' EXIT
printf '%s\n' "$want" > "$new"
chmod 0400 "$new"
sync "$new"
logger -t svc-game-pin -- "$line"
printf '%s\n' "$line" > "$pin_dir/log.jsonl"
sync "$pin_dir/log.jsonl"
mv -- "$new" "$current"
sync "$pin_dir"
[ "$(cat -- "$current")" = "$want" ] || die "the pin file does not read back"
echo "first-pin: written, $sha ($len bytes)"
