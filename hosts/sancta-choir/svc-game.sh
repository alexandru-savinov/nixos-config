#!/usr/bin/env bash
# Serve one pinned static file as a Tailscale Service, and only if its bytes match the pin.
# Inputs (environment): TS (tailscale binary), SVC (service name), DIR (root-owned 0700 dir),
# PIN (the pin file: expected sha256 and length; only svc-game-pin writes it), LIB (svc-game-lib.sh),
# LOCK (lock file),
# WAIT (seconds to wait for tailscaled to be Running; default 90), LOCKWAIT (default 120).
# Verify also takes RUNTIME_DIRECTORY and VERIFY_STATUS_FAILURE_THRESHOLD (default 3).
# Argument: boot | verify | live | stop | stop-post.
#   boot    clear the service first (tailscaled persists Serve config across reboots), then verify and serve.
#           This mode adds the mapping, and the unit clears it on stop or failed start.
#   verify  check the pinned file and any existing mapping, then clear and fail on mismatch.
#           Repeated Serve status failures alert without clearing.
#           A manual clear or a `serve drain` stays in effect.
#   live    for svc-game-pin: succeed only if exactly the pinned file is mapped at this moment.
#           Nothing mapped or an unreadable status fails. It changes nothing.
#   stop    clear the service (unit stop, module disabled, rollback)
#   stop-post  clear the service when systemd reports a failed run.
# It touches only $SVC: never a whole-config reset, never another port or service.
# Residual (accepted): tailscaled reopens the file on each request, so bytes changed after a check
# are served until the next check. The 0700 root dir and the 0400 root file limit that to root.
# There is no built-in pin: a missing or damaged pin file means nothing is served.
set -uo pipefail
# shellcheck source=/dev/null
. "$LIB" || exit 1
mode=${1:-verify}
case "$mode" in
  boot|verify|live|stop) ;;
  stop-post)
    if [ "${SERVICE_RESULT:-}" = success ]; then exit 0; fi
    mode=stop
    ;;
  *) echo "svc-game: unknown mode $mode" >&2; exit 2;;
esac

# One writer at a time: the boot run and the timer's verify run can overlap on the first switch.
exec 9>"$LOCK" || { echo "svc-game: cannot open lock" >&2; exit 1; }
flock -w "${LOCKWAIT:-120}" 9 || { echo "svc-game: lock busy" >&2; exit 1; }

ts_timeout=20
tailscale_cli() {
  local duration=$1
  shift
  timeout -k 1 "$duration" "$TS" "$@"
}
ready() { # tailscaled rejects Serve writes until it is Running
  local deadline=$((SECONDS + ${WAIT:-90})) remaining state
  while [ "$SECONDS" -lt "$deadline" ]; do
    remaining=$((deadline - SECONDS))
    [ "$remaining" -gt 0 ] || return 1
    if [ "$remaining" -gt "$ts_timeout" ]; then remaining=$ts_timeout; fi
    if state=$(tailscale_cli "$remaining" status --json --peers=false 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null) \
      && [ "$state" = Running ]; then return 0; fi
    if [ "$SECONDS" -lt "$deadline" ]; then sleep 1; fi
  done
  return 1
}
# Serve writes share one ETag across all Serve config, so another writer (on another port)
# can make one attempt fail; retry a few times before giving up.
retry() { local i; for i in 1 2 3; do "$@" >/dev/null 2>&1 && return 0; sleep "${RETRY_SLEEP:-2}"; done; return 1; }
clear_svc() {
  if retry tailscale_cli "$ts_timeout" serve clear "$SVC"; then return 0; fi
  echo "svc-game: CLEAR FAILED for $SVC: the previous mapping may still be served" >&2; return 1
}
fail() {
  if [ "$mode" = live ]; then echo "svc-game: $1" >&2; exit 1; fi
  if clear_svc; then echo "svc-game: $1; $SVC cleared" >&2; else echo "svc-game: $1" >&2; fi
  exit 1
}
# The service mapping must be exactly one HTTPS file mapping on 443. Map key sets (TCP ports, Web hosts,
# handler mount points) are exact. Besides the expected fields, a struct may carry only its documented
# fields (Tailscale ipn ServiceConfig, TCPPortHandler, WebServerConfig, HTTPHandler; 1.90.9 to 1.104.x)
# at their zero value. Equality in jq is type-strict, and no // default is used (it would treat false as absent).
pinned_mapping='
  def fields($required; $optional):
    type == "object" and ($required - keys) == [] and (keys - $required - $optional) == [];
  def zero($k; $v): (has($k) | not) or .[$k] == $v;
  fields(["TCP", "Web"]; ["Tun"]) and zero("Tun"; false)
  and (.TCP | type == "object" and keys == ["443"])
  and (.TCP["443"] | fields(["HTTPS"]; ["HTTP", "TCPForward", "TerminateTLS", "ProxyProtocol"])
    and .HTTPS == true and zero("HTTP"; false) and zero("TCPForward"; "")
    and zero("TerminateTLS"; "") and zero("ProxyProtocol"; 0))
  and (.Web | type == "object" and length == 1 and (keys[0] | endswith(":443")))
  and (.Web[] | fields(["Handlers"]; [])
    and (.Handlers | type == "object" and keys == ["/"])
    and (.Handlers["/"] | fields(["Path"]; ["Proxy", "Text", "Redirect", "AcceptAppCaps"])
      and .Path == $file and zero("Proxy"; "") and zero("Text"; "") and zero("Redirect"; "")
      and (zero("AcceptAppCaps"; []) or .AcceptAppCaps == null)))'
status_unavailable() {
  local misses=0 threshold=${VERIFY_STATUS_FAILURE_THRESHOLD:-3}
  if [ -e "$miss_file" ]; then
    if ! IFS= read -r misses < "$miss_file" || ! [[ "$misses" =~ ^(0|[1-9][0-9]*)$ ]]; then
      echo "svc-game: cannot read Serve status miss counter" >&2
      exit 1
    fi
  fi
  if [ "$misses" -lt "$threshold" ]; then
    misses=$((misses + 1))
    printf '%s\n' "$misses" > "$miss_file.tmp" && mv -f -- "$miss_file.tmp" "$miss_file" || exit 1
  fi
  if [ "$misses" -ge "$threshold" ]; then
    echo "svc-game: Serve status unavailable for at least $threshold consecutive verification runs" >&2
    exit 1
  fi
  echo "svc-game: file verified, Serve status unavailable ($misses/$threshold consecutive misses)"
  exit 0
}
# Stop retries the clear without a readiness wait because it may run at shutdown.
if [ "$mode" = stop ]; then clear_svc || exit 1; echo "svc-game: $SVC cleared (stop)"; exit 0; fi
# boot waits for Running before any write; if it never gets there it still tries a clear
# (a clear can succeed while Starting). verify checks the file even when Serve status is unavailable.
if [ "$mode" = boot ] && ! ready; then fail "tailscaled not Running after ${WAIT:-90}s"; fi
# Read under the lock: the pin moves only while its writer holds it.
read_pin "$PIN" || fail "$check_error"
SHA=$PIN_SHA
LEN=$PIN_LEN
if [ "$mode" = boot ]; then clear_svc || exit 1; fi
dir=$DIR
# A trailing slash would make the symlink check follow the link.
while [[ "$dir" == ?*/ ]]; do dir=${dir%/}; done
f="$dir/$SHA.html"
check_game "$dir" "$SHA" "$LEN" || fail "$check_error"
if [ "$mode" = verify ] || [ "$mode" = live ]; then
  # No output, output that is not JSON, or a failed CLI call counts as unavailable.
  read_status() {
    status=$(tailscale_cli "$ts_timeout" serve status --json 2>/dev/null) \
      && values=$(jq -n '[inputs] | length' <<< "$status" 2>/dev/null) && [ "$values" != 0 ]
  }
  if [ "$mode" = live ]; then
    read_status || { sleep "${RETRY_SLEEP:-2}"; read_status; } || fail "Serve status unavailable"
  else
    miss_file=${RUNTIME_DIRECTORY:?}/serve-status-misses
    read_status || status_unavailable
  fi
  # Parseable but ambiguous output is a mismatch: jq would read only part of it.
  [ "$values" = 1 ] || fail "Serve status holds more than one JSON value"
  jq -n --stream "$no_repeated_keys" <<< "$status" >/dev/null 2>&1 || fail "Serve status repeats a JSON key"
  mapping=$(jq -c --arg svc "$SVC" '
    if type == "null" then null
    elif type == "object" and (.Services | type == "object" or type == "null") then .Services[$svc]
    else error("unexpected Serve status shape") end' <<< "$status" 2>/dev/null) \
    || fail "Serve status is not a Serve config"
  reset_status=0
  if [ "$mode" = live ]; then
    [ "$mapping" != null ] || fail "nothing is served"
  else
    rm -f -- "$miss_file" || reset_status=$?
  fi
  if [ "$mapping" != null ]; then
    jq -e --arg file "$f" "$pinned_mapping" <<< "$mapping" >/dev/null 2>&1 \
      || fail "Serve mapping does not match the pinned file"
    # Tailscale 1.90.9 derives the service's host from its name and CurrentTailnet.MagicDNSSuffix.
    if ! suffix=$(tailscale_cli "$ts_timeout" status --json --peers=false 2>/dev/null \
      | jq -er '.CurrentTailnet.MagicDNSSuffix | select(type == "string" and length > 0)' 2>/dev/null); then
      echo "svc-game: cannot verify Serve mapping because the tailnet DNS suffix is unavailable" >&2
      exit 1
    fi
    jq -e --arg hostport "${SVC#svc:}.$suffix:443" '.Web | has($hostport)' \
      <<< "$mapping" >/dev/null 2>&1 || fail "Serve mapping does not match the pinned file"
  fi
  [ "$reset_status" -eq 0 ] || exit 1
  echo "svc-game: $mode ok, $SHA ($LEN bytes)"
  exit 0
fi
retry tailscale_cli "$ts_timeout" serve --service="$SVC" --https=443 --yes "$f" || fail "serve failed"
echo "svc-game: boot ok, $SVC serves $SHA ($LEN bytes)"
