#!/usr/bin/env bash
# Tests for hosts/sancta-choir/svc-game-pin.sh. The fake systemctl runs the real svc-game.sh
# against a fake tailscale that remembers its mapping, so every case can ask for the exact
# checksum that is served, not only for "old or nothing".
set -u
HOST=$1 FIRST=$2
# Optional third argument: run one group only (the groups are independent). Default: all.
GROUP=${3:-all}
group() { [ "$GROUP" = all ] || [ "$GROUP" = "$1" ]; }
# Everything below writes and clears under $T: without a real folder there, stop at once.
T=$(mktemp -d) && [ -n "$T" ] && [ -d "$T" ] && [ -z "$(ls -A "$T")" ] || { echo "no temporary folder" >&2; exit 1; }
readonly T
trap 'chmod -R u+w "$T"; find "$T" -xdev -delete' EXIT
pass=0; failn=0
ok() { pass=$((pass+1)); }
bad() { echo "FAIL: $1"; [ ! -s "$T/err" ] || sed 's/^/      /' "$T/err"; failn=$((failn+1)); }
check() { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2', want '$3'"; fi; }
SH=$(command -v bash)
mkdir "$T/bin"
{ printf '#!%s\n' "$SH"; cat <<'F'
case "$*" in
  "status --json --peers=false") echo '{"BackendState":"Running","CurrentTailnet":{"MagicDNSSuffix":"example.ts.net"}}';;
  "serve status --json")
    [ ! -e "$T/no-status" ] || exit 1
    # The 15 minutes pass while the status is read.
    [ ! -e "$T/slow-status" ] || { rm "$T/slow-status"; echo "9999.25 1.00" > "$T/uptime"; }
    if [ -e "$T/mapping" ]; then
      jq -cn --arg p "$(cat "$T/mapping")" '{Services: {"svc:game": {TCP: {"443": {HTTPS: true}}, Web: {"game.example.ts.net:443": {Handlers: {"/": {Path: $p}}}}}}}'
    else echo '{}'; fi;;
  "serve clear svc:game") rm -f "$T/mapping";;
  "serve --service=svc:game --https=443 --yes "*)
    # A game file listed here makes its own release fail to start.
    if [ -e "$T/refuse-file" ] && [ "${*: -1}" = "$(cat "$T/refuse-file")" ]; then exit 1; fi
    [ -e "$T/serve-lies" ] || printf '%s' "${*: -1}" > "$T/mapping";;
  *) exit 9;;
esac
F
} > "$T/bin/tailscale"
{ printf '#!%s\n' "$SH"; cat <<'F'
# Fake systemctl: $T/units/<unit> exists while it is active; the start limit is 5 without reset-failed.
echo "$*" >> "$T/systemctl.log"
exec 7>&- 8>&- 9>&-
game() { env TS="$T/bin/tailscale" SVC=svc:game DIR="$T/game" PIN="$T/pin/current.json" LOCK="$T/svc.lock" WAIT=2 LOCKWAIT=5 RETRY_SLEEP=0 RUNTIME_DIRECTORY="$T/run" "$BASH" "$HOST/svc-game.sh" "$1" 2>> "$T/game.log" >&2; }
case "$*" in
  "is-active --quiet "*) [ -e "$T/units/$3" ];;
  "show svc-game.service -p Environment --value") cat "$T/old-env";;
  "reset-failed svc-game.service") echo 0 > "$T/starts";;
  # Not loaded without its timer: systemctl then reports an error.
  "reset-failed svc-game-pin-revert.service") [ -e "$T/units/svc-game-pin-revert.timer" ] && [ ! -e "$T/no-reset" ];;
  "restart svc-game.service"|"--no-block restart svc-game.service")
    n=$(( $(cat "$T/starts") + 1 )); echo "$n" > "$T/starts"
    rm -f "$T/units/svc-game.service"
    game stop
    [ "$n" -le 5 ] || exit 1
    game boot || exit 1
    : > "$T/units/svc-game.service";;
  "start svc-game-verify.service") game verify;;
  "start svc-game-pin-revert.timer") [ ! -e "$T/no-timer" ] || exit 1; : > "$T/units/svc-game-pin-revert.timer";;
  "stop svc-game-pin-revert.timer") rm -f "$T/units/svc-game-pin-revert.timer";;
  *) echo "unexpected systemctl $*" >> "$T/unexpected"; exit 1;;
esac
F
} > "$T/bin/systemctl"
{ printf '#!%s\n' "$SH"; cat <<'F'
[ ! -e "$T/no-journal" ] || exit 1
echo "$*" >> "$T/journal"
F
} > "$T/bin/logger"
REAL_SYNC=$(command -v sync); export REAL_SYNC
{ printf '#!%s\n' "$SH"; cat <<'F'
# Fails once: at the call on the pin folder that $T/sync-fails counts down to.
if [ -s "$T/sync-fails" ] && [ "${*: -1}" = "$T/pin" ]; then
  n=$(( $(cat "$T/sync-fails") - 1 )); echo "$n" > "$T/sync-fails"
  if [ "$n" -eq 0 ]; then rm "$T/sync-fails"; exit 1; fi
fi
exec "$REAL_SYNC" "$@"
F
} > "$T/bin/sync"
chmod +x "$T/bin/"*
export UPTIME="$T/uptime" BOOT_ID="$T/boot-id" WINDOW=900 READ_WAIT=2 SERVE="$HOST/svc-game.sh" TS="$T/bin/tailscale" SVC=svc:game RETRY_SLEEP=0
export T HOST PATH="$T/bin:$PATH" LIB="$HOST/svc-game-lib.sh" PIN_DIR="$T/pin" GAME_DIR="$T/game" \
  SYSTEMCTL="$T/bin/systemctl" LOGGER="$T/bin/logger" LOCK="$T/svc.lock" CMD_LOCK="$T/cmd.lock" \
  DEPLOY_PENDING="$T/deployx-pending" DEPLOY_ARMED="$T/deploy-armed" CMD_WAIT=1 REVERT_WAIT=5 LOCKWAIT=2
EXPECT_OWNER=$(id -u); export EXPECT_OWNER

COMMIT=$(printf 'c%.0s' {1..40}); RECORD=$(printf 'd%.0s' {1..40})
declare -A SHA LEN
addgame() { # addgame NAME CONTENT
  local s
  printf '%s\n' "$2" > "$T/new"
  s=$(sha256sum "$T/new" | cut -d' ' -f1)
  SHA[$1]=$s; LEN[$1]=$(stat -c %s "$T/new")
  chmod 0400 "$T/new"; mv -f "$T/new" "$T/game/$s.html"
}
pin() { printf '{"sha256":"%s","length":%s}\n' "${SHA[$1]}" "${LEN[$1]}"; }
setfile() { rm -f "$1"; printf '%s\n' "$2" > "$1"; chmod 0400 "$1"; }
reset() { # a fresh host serving game A, with B and C placed
  chmod -R u+w "$T/pin" "$T/game" 2>/dev/null
  for d in pin game units run; do [ ! -e "$T/$d" ] || find "$T/$d" -xdev -delete; mkdir -m 0700 "$T/$d"; done
  rm -f "$T"/{mapping,journal,no-journal,no-timer,no-reset,refuse-file,no-status,slow-status,serve-lies,sync-fails,deployx-pending,deploy-armed,systemctl.log,game.log}
  echo 0 > "$T/starts"; echo "1000.25 1.00" > "$T/uptime"; echo 11111111-2222-3333-4444-555555555555 > "$T/boot-id"
  addgame A "game a"; addgame B "game bb"; addgame C "game ccc"
  setfile "$T/pin/current.json" "$(pin A)"
  : > "$T/units/svc-game-pin-boot.service"
  systemctl restart svc-game.service
  : > "$T/systemctl.log"; echo 0 > "$T/starts"
}
run() { # run MODE [stdin]; sets rc
  printf '%s' "${2-}" | bash "$HOST/svc-game-pin.sh" "$1" > "$T/out" 2> "$T/err"; rc=$?
}
due() { echo "$(( $(cut -d. -f1 "$T/uptime") + 900 )).25 1.00" > "$T/uptime"; } # the 15 minutes pass
record() { # record NAME [jq filter]
  pin "$1" | jq -c --arg g "$COMMIT" --arg r "$RECORD" ". + {game_commit: \$g, record_commit: \$r, reviewer: \"release review\", verdict: \"GO\"} | ${2:-.}"
}
served() { if [ -e "$T/mapping" ]; then sha256sum "$(cat "$T/mapping")" | cut -d' ' -f1; else echo nothing; fi; }
current() { jq -r .sha256 "$T/pin/current.json"; }
state() { # state NAME LIVE marked|settled
  local m=settled t=settled
  [ ! -e "$T/pin/unconfirmed.json" ] || m=marked
  [ ! -e "$T/units/svc-game-pin-revert.timer" ] || t=marked
  check "$1: served" "$(served)" "${SHA[$2]}"
  check "$1: pin" "$(current)" "${SHA[$2]}"
  check "$1: marker" "$m" "$3"
  check "$1: timer" "$t" "$3"
}
untouched() { # untouched NAME: refused, and nothing at all happened
  check "$1: exit" "$rc" 1
  state "$1" A settled
  check "$1: restarts" "$(grep -c restart "$T/systemctl.log")" 0
}

if group release; then # --- a release, kept
reset; run set "$(record B)"
check "set: exit" "$rc" 0; state "set" B marked
[ ! -e "$T/pin/previous.json" ] && ok || bad "set: previous.json changed before confirm"
check "set: log" "$(jq -r '"\(.action) \(.old) \(.new) \(.game_commit) \(.record_commit) \(.result)"' "$T/pin/log.jsonl")" \
  "set ${SHA[A]} ${SHA[B]} $COMMIT $RECORD attempt"$'\n'"set ${SHA[A]} ${SHA[B]} $COMMIT $RECORD live, unconfirmed"
check "set: journal has the same lines" "$(sed 's/^-t svc-game-pin -- //' "$T/journal")" "$(cat "$T/pin/log.jsonl")"
check "set: no reviewer in the log" "$(grep -c reviewer "$T/pin/log.jsonl")" 0
check "log mode" "$(stat -c %a "$T/pin/log.jsonl")" 600
run show; check "show" "$(jq -c '[.current.sha256, .previous.sha256, .unconfirmed.to.sha256, .timer, (.last_set | length)]' "$T/out")" \
  "[\"${SHA[B]}\",null,\"${SHA[B]}\",true,20]"
run set "$(record C)"; check "set while unconfirmed: exit" "$rc" 1; state "set while unconfirmed" B marked
run confirm; check "confirm: exit" "$rc" 0; state confirm B settled
check "confirm: previous" "$(cat "$T/pin/previous.json")" "$(pin A)"
run confirm; check "second confirm" "$rc" 1
due; run revert; check "late timer: exit" "$rc" 0; state "late timer" B settled
run set "$(record C)"; run confirm; state "next release" C settled
run rollback; check "rollback: exit" "$rc" 0; state rollback B settled
run rollback; check "second rollback: exit" "$rc" 1; state "second rollback stays" B settled
check "only the game is restarted" "$(grep restart "$T/systemctl.log" | sort -u)" "restart svc-game.service"

fi
if group undo; then # --- undoing an unconfirmed release: always exactly "from"
reset; run set "$(record B)"; run confirm; run set "$(record C)"
due; run revert; check "timer: exit" "$rc" 0; state "timer goes back one release, not two" B settled
run set "$(record C)"; run rollback; check "rollback unconfirmed: exit" "$rc" 0; state "rollback unconfirmed" B settled
reset; run set "$(record B)"; due
run confirm; check "confirm after the timer: exit" "$rc" 1; check "confirm after the timer: served" "$(served)" "${SHA[B]}"
due; run revert; state "then the revert" A settled
# Reboot: the mapping is gone, the game is not up, and boot must not wait for it.
reset; run set "$(record B)"; rm -f "$T/mapping" "$T/units/svc-game.service" "$T/units/svc-game-pin-revert.timer"; : > "$T/systemctl.log"
run boot; check "boot: exit" "$rc" 0; check "boot: pin" "$(current)" "${SHA[A]}"; check "boot: no restart" "$(grep -c restart "$T/systemctl.log")" 0
systemctl restart svc-game.service; state "after boot" A settled
# A system switch reruns the boot unit under a running game.
reset; run set "$(record B)"; : > "$T/systemctl.log"; run boot; state "boot unit under a running game" A settled
check "it does not wait" "$(grep restart "$T/systemctl.log")" "--no-block restart svc-game.service"
reset; run boot; check "boot without a marker: exit" "$rc" 0; state "boot without a marker" A settled
# `set` stopped at each step: marker only; marker and previous; pin moved; pin moved back but no restart.
marker() { printf '{"from":%s,"to":%s,"game_commit":"%s","record_commit":"%s","boot_id":"%s","deadline":1}' "$(pin "$1")" "$(pin "$2")" "$COMMIT" "$RECORD" "$(cat "$T/boot-id")"; }
reset; setfile "$T/pin/previous.json" "$(pin C)"; setfile "$T/pin/unconfirmed.json" "$(marker A B)"
due; run revert; check "stopped before the pin moved: exit" "$rc" 0; state "stopped before the pin moved" A settled
check "and previous.json stays" "$(cat "$T/pin/previous.json")" "$(pin C)"
reset; setfile "$T/pin/previous.json" "$(pin C)"; setfile "$T/pin/unconfirmed.json" "$(marker A B)"; setfile "$T/pin/current.json" "$(pin B)"
due; run revert; state "previous.json is not trusted over the marker" A settled
reset; run set "$(record B)"; setfile "$T/pin/current.json" "$(pin A)"
due; run revert; state "interrupted revert runs again" A settled
# States the command did not make: nothing changes, and the exit code is the no-retry one.
reset; run set "$(record B)"; setfile "$T/pin/current.json" "$(pin C)"
due; run revert; check "unknown pin: exit" "$rc" 3; check "unknown pin: kept" "$(current)" "${SHA[C]}"; [ -e "$T/pin/unconfirmed.json" ] && ok || bad "unknown pin: marker gone"
for m in '{}' '' "$(marker A B | jq -c '. + {extra: 1}')" "$(marker A B | jq -c '.to.sha256 = "x"')"; do
  reset; run set "$(record B)"; setfile "$T/pin/unconfirmed.json" "$m"
  due; run revert; check "damaged marker: exit" "$rc" 3; check "damaged marker: pin" "$(current)" "${SHA[B]}"
  run confirm; check "damaged marker: confirm" "$rc" 1
done

fi
if group failure; then # --- a release that does not start
reset; printf '%s' "$T/game/${SHA[B]}.html" > "$T/refuse-file"
run set "$(record B)"; check "failed restart: exit" "$rc" 1; state "failed restart" A settled
check "failed restart: log" "$(tail -n 1 "$T/pin/log.jsonl" | jq -r .result)" reverted
reset; : > "$T/no-timer"; run set "$(record B)"; check "no timer: exit" "$rc" 1; state "no timer, no release" A settled
# After 5 starts in an hour the unit refuses to start until reset-failed.
reset; run set "$(record B)"; echo 5 > "$T/starts"; due; run revert
check "start limit: exit" "$rc" 0; state "start limit" A settled
# The game does not come back either: the marker stays, and the next try finishes.
reset; run set "$(record B)"; printf '%s' "$T/game/${SHA[A]}.html" > "$T/refuse-file"
due; run revert; check "revert without a game: exit" "$rc" 1; check "revert without a game: served" "$(served)" nothing
rm "$T/refuse-file"; due; run revert; check "revert retry: exit" "$rc" 0; state "revert retry" A settled

fi
if group records; then # --- refused records and files
refused() { reset; run set "$2"; untouched "$1"; check "$1: no log" "$(cat "$T/pin/log.jsonl" 2>/dev/null)" ""; }
refused "empty record" ""
refused "not JSON" "GO"
refused "no GO" "$(record B '.verdict = "NO-GO"')"
refused "GO in lower case" "$(record B '.verdict = "go"')"
refused "no verdict" "$(record B 'del(.verdict)')"
refused "unknown field" "$(record B '. + {path: "/etc/passwd"}')"
refused "repeated key" "$(record B | sed 's/^{/{"verdict":"NO",/')"
refused "two records" "$(record B)$(record B)"
refused "upper-case checksum" "$(record B '.sha256 |= ascii_upcase')"
refused "checksum with a path" "$(record B '.sha256 = "../" + .sha256[3:]')"
refused "checksum with a newline" "$(record B '.sha256 += "\n"')"
refused "wrong length" "$(record B '.length += 1')"
refused "length zero" "$(record B '.length = 0')"
refused "length as text" "$(record B '.length |= tostring')"
refused "short game commit" "$(record B '.game_commit = "abc"')"
refused "no record commit" "$(record B 'del(.record_commit)')"
refused "reviewer with a newline" "$(record B '.reviewer = "a\nb"')"
refused "wrong checksum" "$(record B '.sha256 = ("0" * 64)')"
refused "too long" "$(record B | jq -c '.reviewer = ("a" * 5000)')"
refused "already live" "$(record A)"
fi
if group situations; then # --- refused files and situations
reset; B="$T/game/${SHA[B]}.html"
reset; chmod 0600 "$B"; printf 'game xx\n' > "$B"; chmod 0400 "$B"; run set "$(record B)"; untouched "changed file"
reset; chmod 0444 "$B"; run set "$(record B)"; untouched "readable file"
reset; mv "$B" "$T/elsewhere"; ln -s "$T/elsewhere" "$B"; run set "$(record B)"; untouched "symlinked file"
reset; mv "$T/game/${SHA[A]}.html" "$T/elsewhere"; run set "$(record B)"; check "old file gone: exit" "$rc" 1; check "old file gone: pin" "$(current)" "${SHA[A]}"
reset; EXPECT_OWNER=$((EXPECT_OWNER + 1)) run set "$(record B)"; untouched "wrong owner"
reset; mv "$T/pin/current.json" "$T/elsewhere"; ln -s "$T/elsewhere" "$T/pin/current.json"; run set "$(record B)"; check "symlinked pin: exit" "$rc" 1; rm "$T/pin/current.json"

reset; : > "$T/deployx-pending"; run set "$(record B)"; untouched "installation pending"
reset; : > "$T/deploy-armed"; run set "$(record B)"; untouched "installation armed"
reset; : > "$T/units/deployx-deadman.timer"; run set "$(record B)"; untouched "installation timer"
reset; exec 6>"$T/deployx-pending.lock"; flock 6; run set "$(record B)"; exec 6>&-; untouched "installation busy"
reset; exec 6>"$T/cmd.lock"; flock 6; run set "$(record B)"; exec 6>&-; untouched "two at once"
reset; rm "$T/units/svc-game-pin-boot.service"; run set "$(record B)"; untouched "boot unit not active"
reset; : > "$T/no-journal"; run set "$(record B)"; untouched "no journal"
reset; mkdir "$T/pin/log.jsonl"; run set "$(record B)"; untouched "no log file"; rmdir "$T/pin/log.jsonl"
reset; run rollback; untouched "rollback without a previous pin"
reset; run set "$(record B)"; run confirm; mv "$T/game/${SHA[A]}.html" "$T/elsewhere"; run rollback
check "rollback without its file: exit" "$rc" 1; state "rollback without its file" B settled
reset; run set "$(record B)"; run confirm; setfile "$T/pin/current.json" damaged; run rollback; state "rollback from a damaged pin" A settled
# The service's lock is busy: the release gives up; the revert that follows waits its turn.
reset; exec 6>"$T/svc.lock"; flock 6; run set "$(record B)"; exec 6>&-
check "service lock busy: exit" "$rc" 1; check "service lock busy: pin" "$(current)" "${SHA[A]}"; due; run revert; state "service lock busy, then the timer" A settled
run bogus; check "unknown word" "$rc" 2

fi
if group repairs; then # --- repairs after the review of 28 December, by finding
# M1: a release that goes back leaves the way back alone.
ab() { reset; run set "$(record B)"; run confirm; }
back() { # back NAME: B is live again, and rollback still reaches A
  check "M1 $1: previous" "$(cat "$T/pin/previous.json")" "$(pin A)"; state "M1 $1" B settled
  run rollback; check "M1 $1: rollback exit" "$rc" 0; state "M1 $1, then rollback" A settled
}
ab; run set "$(record C)"; due; run revert; back "after the timer"
ab; run set "$(record C)"; run rollback; back "after rollback of the release"
ab; printf '%s' "$T/game/${SHA[C]}.html" > "$T/refuse-file"; run set "$(record C)"; back "after a failed start"
ab; run set "$(record C)"; rm -f "$T/mapping" "$T/units/svc-game.service"; run boot; systemctl restart svc-game.service; back "after a reboot"
run rollback; check "M1 rollback to the same version: exit" "$rc" 1; state "M1 rollback to the same version" A settled
# confirm stopped after its decision, before it wrote previous.json
ab; run set "$(record C)"; rm "$T/pin/unconfirmed.json" "$T/units/svc-game-pin-revert.timer"; run rollback; state "M1 interrupted confirm: one version back, not two" B settled
# C4: a failed write or sync before the switch stops the release.
for k in 1 2 3; do
  reset; echo "$k" > "$T/sync-fails"; run set "$(record B)"
  check "C4 sync $k fails: exit" "$rc" 1; state "C4 sync $k fails" A settled
done
REAL_JQ=$(command -v jq); export REAL_JQ
{ printf '#!%s\n' "$SH"; echo 'case "$*" in *"to: \$to, game_commit: \$g,"*) exit 1;; esac; exec "$REAL_JQ" "$@"'; } > "$T/bin/jq"; chmod +x "$T/bin/jq"; hash -r
reset; B_RECORD=$(record B); run set "$B_RECORD"; rm "$T/bin/jq"; hash -r; check "C4 marker not made: exit" "$rc" 1; state "C4 marker not made" A settled
check "C4 marker not made: reason" "$(cat "$T/err")" "svc-game-pin: REFUSED: the marker cannot be made"
# C5: no temporary folder, no test run.
TMPDIR=/nonexistent/folder bash "$0" "$HOST" "$FIRST" none > "$T/out" 2>&1; check "C5 no temporary folder: exit" "$?" 1
check "C5 it stops at once" "$(cat "$T/out" | grep -v mktemp)" "no temporary folder"
# C6: the deadline decides, not the timer.
reset; run set "$(record B)"; due; run confirm; check "C6 late, timer still active: exit" "$rc" 1; state "C6 late, timer still active" B marked
run revert; state "C6 then the revert" A settled
reset; run set "$(record B)"; echo 99999999-2222-3333-4444-555555555555 > "$T/boot-id"; run confirm; check "C6 after a reboot: exit" "$rc" 1
reset; run set "$(record B)"; run revert; check "C6 a late timer of an older release: exit" "$rc" 0; state "C6 a late timer of an older release" B marked
# C7: only the exact live mapping confirms.
reset; run set "$(record B)"; rm "$T/mapping"; run confirm; check "C7 nothing served: exit" "$rc" 1; [ -e "$T/pin/unconfirmed.json" ] && ok || bad "C7 nothing served: confirmed"
reset; run set "$(record B)"; : > "$T/no-status"; run confirm; check "C7 status unreadable: exit" "$rc" 1; state "C7 status unreadable" B marked
reset; run set "$(record B)"; printf '%s' "$T/game/${SHA[A]}.html" > "$T/mapping"; run confirm; check "C7 other game served: exit" "$rc" 1; [ -e "$T/pin/unconfirmed.json" ] && ok || bad "C7 other game served: confirmed"
reset; : > "$T/serve-lies"; run set "$(record B)"; check "C7 set with nothing served: exit" "$rc" 1; check "C7 set with nothing served: pin" "$(current)" "${SHA[A]}"
# C8: a settled rollback waits for no installation, and undoing a release never asks.
ab; : > "$T/deployx-pending"; run rollback; check "C8 installation pending: exit" "$rc" 1; state "C8 installation pending" B settled
ab; : > "$T/deploy-armed"; run rollback; check "C8 installation armed: exit" "$rc" 1; state "C8 installation armed" B settled
ab; : > "$T/units/deployx-deadman.timer"; run rollback; check "C8 installation timer: exit" "$rc" 1; state "C8 installation timer" B settled
ab; exec 6>"$T/deployx-pending.lock"; flock 6; run rollback; exec 6>&-; check "C8 installation busy: exit" "$rc" 1; state "C8 installation busy" B settled
for m in rollback revert boot; do
  reset; run set "$(record B)"; : > "$T/deployx-pending"; : > "$T/deploy-armed"; exec 6>"$T/deployx-pending.lock"; flock 6; due; run $m; exec 6>&-
  check "C8 $m of a release always works: exit" "$rc" 0; state "C8 $m of a release always works" A settled
done
# C9: the whole record, no NUL, no waiting under a lock.
feed() { bash "$HOST/svc-game-pin.sh" set > "$T/out" 2> "$T/err"; rc=$?; }
reset; feed < <(record B; printf '%5000s' ''; echo '{"verdict":"NO"}'); untouched "C9 more after 4096 bytes"
reset; feed < <(record B; printf '\0'); untouched "C9 NUL at the end"
reset; feed < <(record B | sed 's/GO/G\x00O/'); untouched "C9 NUL inside"
reset; { sleep 4 | bash "$HOST/svc-game-pin.sh" set > /dev/null 2>&1; echo "${PIPESTATUS[1]}" > "$T/stalled"; } & sleep 1
run confirm; check "C9 a stalled record holds no lock" "$(cat "$T/err")" "svc-game-pin: REFUSED: no release is waiting"
wait $!; check "C9 a stalled record: exit" "$(cat "$T/stalled")" 1; rc=1; untouched "C9 a stalled record"
fi
if group second; then # --- repairs after the second review of 28 December, by its numbers
ab() { reset; run set "$(record B)"; run confirm; }
previous() { check "$1: previous" "$(cat "$T/pin/previous.json")" "$(pin "$2")"; }
last() { tail -n 1 "$T/pin/log.jsonl" | jq -r .result; }
# 5: after a rollback current.json and previous.json are one file with two names, and mv refuses
# to move one name of a file over another.
ab; run rollback; run set "$(record B)"; run confirm
check "5 confirm after a rollback: exit" "$rc" 0; check "5 confirm after a rollback: no warning" "$(grep -c WARNING "$T/err")" 0
state "5 confirm after a rollback" B settled; previous "5 confirm after a rollback" A
[ ! -e "$T/pin/undo.json" ] && ok || bad "5 confirm after a rollback: undo.json is left"
run rollback; check "5 then rollback: exit" "$rc" 0; state "5 then rollback" A settled
run set "$(record C)"; check "5 then set: exit" "$rc" 0; state "5 then set" C marked
run rollback; check "5 then undo it: exit" "$rc" 0; state "5 then undo it" A settled
run set "$(record C)"; run confirm; run rollback; check "5 once more round: exit" "$rc" 0; state "5 once more round" A settled; previous "5 once more round" A
# 3: an undo.json that cannot be read is kept, and nothing is done over it.
for m in set rollback; do
  ab; setfile "$T/pin/undo.json" damaged; run $m "$(record C)"
  check "3 unreadable undo.json, $m: exit" "$rc" 1; state "3 unreadable undo.json, $m" B settled; previous "3 unreadable undo.json, $m" A
  check "3 unreadable undo.json, $m: kept" "$(cat "$T/pin/undo.json" 2>&1)" damaged
done
ab; setfile "$T/pin/undo.json" "$(pin B)"; run rollback; check "3 redundant undo.json: exit" "$rc" 0; state "3 redundant undo.json" A settled
# 6: a rollback that stopped after the pin moved can be run again.
ab; printf '%s' "$T/game/${SHA[A]}.html" > "$T/refuse-file"; run rollback; check "6 the game does not start: exit" "$rc" 1; check "6 the game does not start: pin" "$(current)" "${SHA[A]}"
rm "$T/refuse-file"; run rollback; check "6 again: exit" "$rc" 0; state "6 again" A settled
ab; echo 1 > "$T/sync-fails"; run rollback; check "6 sync fails: exit" "$rc" 1
run rollback; check "6 sync fails, again: exit" "$rc" 0; state "6 sync fails, again" A settled
ab; run rollback; printf '%s' "$T/game/${SHA[B]}.html" > "$T/mapping"; run rollback; check "6 wrong mapping: exit" "$rc" 0; state "6 wrong mapping" A settled
: > "$T/systemctl.log"; run rollback; check "6 really live: exit" "$rc" 1; check "6 really live: no restart" "$(grep -c restart "$T/systemctl.log")" 0
# 2: before the marker is gone a failure refuses; after that the release is confirmed.
ab; run set "$(record C)"; echo 1 > "$T/sync-fails"; run confirm
check "2 sync before the decision: exit" "$rc" 1; state "2 sync before the decision" C marked
check "2 sync before the decision: not in the log" "$(jq -r 'select(.action == "confirm") | .new + .result' "$T/pin/log.jsonl" | grep -c "${SHA[C]}confirmed")" 0
due; run revert; state "2 then the timer" B settled
ab; run set "$(record C)"; echo 2 > "$T/sync-fails"; run confirm
check "2 sync after the decision: exit" "$rc" 0; state "2 sync after the decision" C settled; previous "2 sync after the decision" B
check "2 sync after the decision: warning" "$(grep -c WARNING "$T/err")" 1; check "2 sync after the decision: log" "$(last)" confirmed
ab; run set "$(record C)"; : > "$T/no-journal"; run confirm; check "2 no journal: exit" "$rc" 1; state "2 no journal" C marked
check "2 no journal: not in the log" "$(jq -r 'select(.action == "confirm") | .new + .result' "$T/pin/log.jsonl" | grep -c "${SHA[C]}confirmed")" 0
# 1: the time is over while the live check runs.
reset; run set "$(record B)"; : > "$T/slow-status"; run confirm
check "1 late during the live check: exit" "$rc" 1; state "1 late during the live check" B marked
check "1 late during the live check: not in the log" "$(jq -r .result "$T/pin/log.jsonl" | grep -cx confirmed)" 0
run revert; state "1 then the timer" A settled
# 7: the revert unit's failures are cleared while its timer runs, or there is no release.
reset; run set "$(record B)"
check "7 the timer, then the reset" "$(grep -e 'reset-failed svc-game-pin-revert' -e 'start svc-game-pin-revert' "$T/systemctl.log")" \
  "start svc-game-pin-revert.timer"$'\n'"reset-failed svc-game-pin-revert.service"
check "7 the way back is ready: exit" "$rc" 0; state "7 the way back is ready" B marked
reset; : > "$T/no-reset"; run set "$(record B)"; check "7 the reset fails: exit" "$rc" 1; state "7 the reset fails" A settled
check "7 the reset fails: B was never served" "$(jq -r .result "$T/pin/log.jsonl" | grep -c live)$(grep -c "${SHA[B]}" "$T/game.log")" 00
# 10: show still answers when a file is damaged.
# The marker is not here: its filter in show never gives false, so nothing was printed twice.
for f in current previous; do
  ab; setfile "$T/pin/$f.json" '{"sha256":"x"}'
  run show; check "10 show, damaged $f: exit" "$rc" 0; check "10 show, damaged $f" "$(jq -r ".$f" "$T/out")" unreadable
done
# What the last message says about the timer is true.
retry() { printf '%s' "$T/game/${SHA[A]}.html" > "$T/refuse-file"; run set "$(record B)"; check "$1: exit" "$rc" 1; check "$1: message" "$(tail -n 1 "$T/err")" "$2"; }
reset; : > "$T/no-timer"; retry "no timer and no way back" "svc-game-pin: going back failed and no timer runs: run rollback"
reset; : > "$T/serve-lies"; retry "timer and no way back" "svc-game-pin: going back failed; the timer tries again"
fi
if group first; then # --- the first pin
first() { bash "$FIRST" > "$T/out" 2> "$T/err"; rc=$?; }
oldhost() { reset; rm -f "$T/pin/current.json"; echo "TS=/x SVC=svc:game DIR=$T/game SHA=${SHA[A]} LEN=${LEN[A]} LOCK=/y" > "$T/old-env"; }
oldhost; first; check "first pin: exit" "$rc" 0; check "first pin" "$(cat "$T/pin/current.json")" "$(pin A)"
check "first pin: mode" "$(stat -c %a "$T/pin/current.json")" 400
check "first pin: first log line" "$(jq -r '"\(.action) \(.new) \(.result)"' "$T/pin/log.jsonl")" "first-pin ${SHA[A]} matches the running system"
systemctl restart svc-game.service; state "first pin serves" A settled
first; check "first pin again: exit" "$rc" 0; check "first pin again: one line" "$(wc -l < "$T/pin/log.jsonl")" 1
run set "$(record B)"; check "release after the first pin" "$rc" 0
nofirst() { first; check "$1: exit" "$rc" 1; [ ! -e "$T/pin/current.json" ] && ok || bad "$1: a pin was written"; }
oldhost; sed -i "s/LEN=[0-9]*/LEN=999/" "$T/old-env"; nofirst "first pin, wrong length"
oldhost; sed -i "s/SHA=[0-9a-f]*/SHA=${SHA[B]}/" "$T/old-env"; nofirst "first pin, other file's length"
oldhost; echo "SVC=svc:game DIR=$T/game" > "$T/old-env"; nofirst "first pin, no pin in the unit"
oldhost; rm "$T/units/svc-game.service"; nofirst "first pin, game not running"
oldhost; setfile "$T/pin/current.json" "$(pin B)"; first; check "first pin, another pin: exit" "$rc" 1; check "another pin stays" "$(current)" "${SHA[B]}"

fi
check "unexpected systemctl calls" "$(cat "$T/unexpected" 2>/dev/null)" ""
echo "svc-game-pin tests: $pass passed, $failn failed"
[ $failn -eq 0 ] && [ $pass -gt 1 ]
