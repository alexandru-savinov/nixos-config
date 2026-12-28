# svc-game-pin: change which reviewed game file svc-game serves, without a system installation.
# Only this command writes the pin; the service only reads it.
# Argument: set | confirm | rollback | show, and for its own two units revert | boot.
#   set       read one release record on stdin, check it and the file, switch, restart the game.
#             Unconfirmed after 15 minutes, the previous pin comes back by itself.
#   confirm   keep the release: stop the timer.
#   rollback  undo an unconfirmed release, or go back to previous.json.
#   show      print the state as JSON.
#   revert    (timer unit) undo an unconfirmed release.
#   boot      (boot unit, ordered before svc-game) the same after a reboot; never waits for the game.
# The record names no path: the file is always GAME_DIR/<sha256>.html. Game files are never
# copied or deleted here, nothing is fetched, and no unit but svc-game is restarted.
# Inputs (environment): LIB, PIN_DIR, GAME_DIR, SYSTEMCTL, LOGGER, LOCK (the service's lock),
# CMD_LOCK, DEPLOY_PENDING and DEPLOY_ARMED (a system installation waiting for its commit).
#
# Accepted residuals
# The command trusts the record it is handed (see the wrapper on the operator's machine). Root here
# can change the system anyway.
# The game is away for some seconds during a restart. A timed verify that falls exactly between the
# pin's move and the restart sees the old mapping, clears it and alerts; the restart serves again.
# A damaged marker is never guessed at: nothing changes, the alert fires, root must look.
set -uo pipefail
umask 077
# shellcheck source=/dev/null
. "$LIB"
CUR=$PIN_DIR/current.json
PREV=$PIN_DIR/previous.json
MARK=$PIN_DIR/unconfirmed.json
LOG=$PIN_DIR/log.jsonl
TIMER=svc-game-pin-revert.timer
mode=${1:-}
case "$mode" in set|confirm|rollback|show|revert|boot) ;; *) echo "usage: svc-game-pin set|confirm|rollback|show" >&2; exit 2;; esac

say() { echo "svc-game-pin: $*" >&2; }
refuse() { say "REFUSED: $*"; exit 1; }

put() { # put FILE CONTENT: replace FILE in one move, on disk before it returns
  local t
  t=$(mktemp "$PIN_DIR/.new.XXXXXXXX") || return 1
  if printf '%s\n' "$2" > "$t" && chmod 0400 "$t" && sync "$t" && mv -f -- "$t" "$1"; then
    sync "$PIN_DIR"; return 0
  fi
  rm -f -- "$t"
  return 1
}
pin_json() { jq -cn --arg s "$1" --argjson l "$2" '{sha256: $s, length: $l}'; }

# Move the pin to "SHA LEN". Going back links previous.json, so it works on a full disk.
move_pin() {
  local t="$PIN_DIR/.link.$$"
  if read_pin "$PREV" && [ "$PIN_SHA $PIN_LEN" = "$1" ]; then
    rm -f -- "$t"
    if ln -- "$PREV" "$t" && mv -f -- "$t" "$CUR"; then rm -f -- "$t"; sync "$PIN_DIR"; return 0; fi
    rm -f -- "$t"
  fi
  put "$CUR" "$(pin_json "${1% *}" "${1#* }")"
}
# Run a function under the service's lock, and release it: the service takes it too.
with_service_lock() {
  local rc=0
  exec 7>"$LOCK" || return 1
  if flock -w "${LOCKWAIT:-180}" 7; then "$@" || rc=1; else rc=1; say "the service's lock is busy"; fi
  exec 7>&-
  return "$rc"
}

# One line per event: system journal and root-only file. No file contents, no names.
from=; to=; game_commit=; record_commit=
log() { # log ACTION RESULT
  local line rc=0
  line=$(jq -cn --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg action "$1" --arg result "$2" \
    --arg from "${from% *}" --arg to "${to% *}" --arg game "$game_commit" --arg record "$record_commit" \
    '{time: $time, action: $action, old: $from, new: $to, game_commit: $game, record_commit: $record, result: $result}') || return 1
  "$LOGGER" -t svc-game-pin -- "$line" || rc=1
  { printf '%s\n' "$line" >> "$LOG" && sync "$LOG"; } || rc=1
  return "$rc"
}

read_marker() {
  local out
  out=$(read_state "$MARK" 'if only(["from", "to", "game_commit", "record_commit"])
    and (.from | pin) and (.to | pin) and (.game_commit | hex(40)) and (.record_commit | hex(40))
    then "\(.from | flat) \(.to | flat) \(.game_commit) \(.record_commit)" else false end') || return 1
  # shellcheck disable=SC2086
  set -- $out
  from="$1 $2"; to="$3 $4"; game_commit=$5; record_commit=$6
}
marked() { [ -e "$MARK" ] || [ -L "$MARK" ]; }
clear_marker() { rm -f -- "$MARK" && sync "$PIN_DIR"; }

restart_game() {
  # The unit allows 5 starts an hour; reset-failed also clears that count, so going back always works.
  "$SYSTEMCTL" reset-failed svc-game.service 2>/dev/null
  "$SYSTEMCTL" restart svc-game.service && "$SYSTEMCTL" start svc-game-verify.service
}

# Undo the unconfirmed release: only if the pin is exactly the marker's "to", and back to exactly
# its "from". The marker goes last, so an interrupted or failed revert can run again.
# Returns 3 when the state is not one this command made: nothing is changed then.
revert() {
  if ! read_marker; then say "the unconfirmed marker is unreadable; nothing changed"; return 3; fi
  read_pin "$CUR" || { say "$check_error; nothing changed"; log "$mode" "nothing changed: pin unreadable"; return 3; }
  case "$PIN_SHA $PIN_LEN" in
    "$to") with_service_lock move_pin "$from" || { say "could not write the previous pin"; log "$mode" "revert failed: pin not written"; return 1; };;
    "$from") ;;
    *) say "the pin is neither side of the unconfirmed release; nothing changed"
       log "$mode" "nothing changed: unknown pin"; return 3;;
  esac
  if [ "$mode" = boot ]; then
    # svc-game is ordered after this unit: waiting for it here would never end.
    if "$SYSTEMCTL" is-active --quiet svc-game.service; then
      "$SYSTEMCTL" --no-block restart svc-game.service || return 1
    fi
  else
    restart_game || { say "the previous pin is back, but the game did not start"; log "$mode" "revert failed: game did not start"; return 1; }
  fi
  clear_marker || return 1
  "$SYSTEMCTL" stop "$TIMER" 2>/dev/null
  log "$mode" "reverted"
  say "back to ${from% *}"
}

if [ "$mode" = show ]; then
  state() { # a pin or marker as JSON, null when absent, "unreadable" when it fails a check
    if ! [ -e "$1" ] && ! [ -L "$1" ]; then echo null; elif read_state "$1" "$2"; then :; else echo '"unreadable"'; fi
  }
  timer=false; "$SYSTEMCTL" is-active --quiet "$TIMER" && timer=true
  jq -n --argjson current "$(state "$CUR" 'if pin then tojson else false end')" \
    --argjson previous "$(state "$PREV" 'if pin then tojson else false end')" \
    --argjson unconfirmed "$(state "$MARK" tojson)" --argjson timer "$timer" \
    --arg last_set "$(jq -rR 'fromjson? | select(.action == "set" and .result == "attempt") | .time' "$LOG" 2>/dev/null | tail -n 1)" \
    '{current: $current, previous: $previous, unconfirmed: $unconfirmed, timer: $timer, last_set: $last_set}'
  exit
fi

check_dir "$PIN_DIR" || refuse "pin $check_error"
exec 9>"$CMD_LOCK" || refuse "cannot open the command's lock"
# Only the timer waits long. The boot unit must not: a restart of the game by a command that holds
# this lock can start it, when it failed earlier.
wait=${CMD_WAIT:-5}
[ "$mode" != revert ] || wait=${REVERT_WAIT:-900}
flock -w "$wait" 9 || refuse "another svc-game-pin is running"

case "$mode" in
  revert|boot)
    marked || exit 0
    revert
    ;;

  set)
    marked && refuse "a release is still unconfirmed: confirm it or roll it back first"
    # The boot unit must be settled, or the restart below would start it and undo this release.
    "$SYSTEMCTL" is-active --quiet svc-game-pin-boot.service || refuse "svc-game-pin-boot.service is not active"
    # deploy-choir takes this lock when it arms, and refuses while the marker exists.
    exec 8>"$DEPLOY_PENDING.lock" || refuse "cannot open the installation lock"
    flock -n 8 || refuse "a system installation is busy"
    if [ -e "$DEPLOY_PENDING" ] || [ -e "$DEPLOY_ARMED" ] || "$SYSTEMCTL" is-active --quiet deployx-deadman.timer; then
      refuse "a system installation is still unconfirmed"
    fi

    record=$(head -c 4096 | strict_json 'if only(["game_commit", "sha256", "length", "reviewer", "verdict", "record_commit"])
      and (.game_commit | hex(40)) and (.record_commit | hex(40)) and (.sha256 | hex(64)) and (.length | len)
      and (.reviewer | type == "string" and test("\\A[A-Za-z0-9][A-Za-z0-9 ._-]{0,59}\\z")) and .verdict == "GO"
      then "\(flat) \(.game_commit) \(.record_commit)" else false end') || refuse "the record is incomplete, malformed or has no GO"
    # shellcheck disable=SC2086
    set -- $record
    to="$1 $2"; game_commit=$3; record_commit=$4

    read_pin "$CUR" || refuse "$check_error"
    from="$PIN_SHA $PIN_LEN"
    [ "$from" != "$to" ] || refuse "this version is already live"
    check_game "$GAME_DIR" "${to% *}" "${to#* }" || refuse "new game file: $check_error"
    # Without the old file there would be nothing to go back to.
    check_game "$GAME_DIR" "${from% *}" "${from#* }" || refuse "live game file: $check_error"

    # The checks above may have read a fresh copy from memory. It must be on disk before the pin
    # names it, or a power loss leaves an empty file behind a valid pin.
    sync "$GAME_DIR/${to% *}.html" "$GAME_DIR/${from% *}.html" "$GAME_DIR" || refuse "the game files cannot be written to disk"

    log set attempt || refuse "the log cannot be written"
    put "$MARK" "$(jq -cn --argjson from "$(pin_json "${from% *}" "${from#* }")" --argjson to "$(pin_json "${to% *}" "${to#* }")" \
      --arg g "$game_commit" --arg r "$record_commit" '{from: $from, to: $to, game_commit: $g, record_commit: $r}')" \
      || refuse "the unconfirmed marker cannot be written"
    exec 8>&-
    "$SYSTEMCTL" stop "$TIMER" 2>/dev/null
    switch() { put "$PREV" "$(pin_json "${from% *}" "${from#* }")" && move_pin "$to"; }
    if "$SYSTEMCTL" start "$TIMER" && with_service_lock switch && restart_game; then
      log set "live, unconfirmed" || say "WARNING: the result could not be logged"
      say "live: ${to% *}. Unconfirmed: run confirm within 15 minutes, or it goes back"
      exit 0
    fi
    say "the release failed; going back"
    revert || say "going back failed; the timer tries again"
    exit 1
    ;;

  confirm)
    marked || refuse "no release is waiting"
    read_marker || refuse "the unconfirmed marker is unreadable"
    read_pin "$CUR" || refuse "$check_error"
    [ "$PIN_SHA $PIN_LEN" = "$to" ] || refuse "the live pin is not the unconfirmed release"
    "$SYSTEMCTL" is-active --quiet "$TIMER" || refuse "the 15 minutes are over"
    "$SYSTEMCTL" is-active --quiet svc-game.service || refuse "the game is not running"
    "$SYSTEMCTL" start svc-game-verify.service || refuse "the game does not verify"
    log confirm confirmed || refuse "the log cannot be written"
    clear_marker || refuse "the marker cannot be removed"
    "$SYSTEMCTL" stop "$TIMER"
    say "confirmed: ${to% *}"
    ;;

  rollback)
    if marked; then revert; exit; fi
    read_pin "$PREV" || refuse "no usable previous pin: $check_error"
    to="$PIN_SHA $PIN_LEN"
    check_game "$GAME_DIR" "${to% *}" "${to#* }" || refuse "previous game file: $check_error"
    # A damaged current.json does not block going back.
    read_pin "$CUR" && from="$PIN_SHA $PIN_LEN"
    log rollback attempt || say "WARNING: the attempt could not be logged"
    with_service_lock move_pin "$to" || { say "could not write the previous pin"; exit 1; }
    restart_game || { log rollback "failed: game did not start"; say "the pin is back, but the game did not start"; exit 1; }
    log rollback "done" || say "WARNING: the result could not be logged"
    say "back to ${to% *}"
    ;;
esac
