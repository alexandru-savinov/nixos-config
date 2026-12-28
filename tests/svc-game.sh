#!/usr/bin/env bash
# Tests for hosts/sancta-choir/svc-game.sh with a fake tailscale that logs its calls.
# Runs inside the Nix sandbox: the fake's shebang is the resolved bash, not /usr/bin/env.
set -u
unset SERVICE_RESULT VERIFY_STATUS_FAILURE_THRESHOLD
SCRIPT=$1
export LIB=$3 # hosts/sancta-choir/svc-game-lib.sh
FIXTURE=$2 # tests/fixtures/svc-game-serve-status-1.90.9.json (sanitized `tailscale serve status --json`)
# Everything below writes and clears under $T: without a real folder there, stop at once.
T=$(mktemp -d) && [ -n "$T" ] && [ -d "$T" ] && [ -z "$(ls -A "$T")" ] || { echo "no temporary folder" >&2; exit 1; }
readonly T
trap 'chmod -R u+w "$T"; find "$T" -xdev -delete' EXIT
pass=0; failn=0
ok() { pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failn=$((failn+1)); }
mkdir -p "$T/bin" "$T/game" "$T/run" "$T/pin"
chmod 0700 "$T/game" "$T/pin"
REAL_TIMEOUT=$(command -v timeout)
export REAL_TIMEOUT
{ printf '#!%s\n' "$(command -v bash)"; cat <<'F'
if [[ $1 == -k && $2 == 1 && $3 =~ ^([1-9]|1[0-9]|20)$ ]]; then
  export TIMED_TAILSCALE=1
fi
exec "$REAL_TIMEOUT" "$@"
F
} > "$T/bin/timeout"
{ printf '#!%s\n' "$(command -v bash)"; cat <<'F'
printf '%s\n' "$*" >> "$CALL_LOG"
[ "${TIMED_TAILSCALE:-}" = 1 ] || printf '%s\n' "$*" >> "$UNTIMED_LOG"
case "$*" in
  "status --json --peers=false")
    if [ "${FAKE_NOT_RUNNING:-}" = 1 ]; then echo '{"BackendState":"Starting"}'; else echo '{"BackendState":"Running","CurrentTailnet":{"MagicDNSSuffix":"example.ts.net"}}'; fi
    exit 0;;
  "serve status --json")
    [ "${FAKE_SERVE_STATUS_FAIL:-}" = 1 ] && exit 1
    printf '%s\n' "$FAKE_SERVE_STATUS_JSON"
    exit 0;;
esac
echo "$*" >> "$LOG"
[ "${1:-} ${2:-}" = "serve clear" ] && { [ "${FAKE_CLEAR_FAIL:-}" = 1 ] && exit 1; exit 0; }
[ "${FAKE_SERVE_FAIL:-}" = 1 ] && [ "${1:-}" = serve ] && exit 1
exit 0
F
} > "$T/bin/tailscale"
chmod +x "$T/bin/tailscale" "$T/bin/timeout"
printf 'hello game\n' > "$T/content"
SHA=$(sha256sum "$T/content" | cut -d' ' -f1); LEN=$(stat -c %s "$T/content")
run() { # run <mode>; sets rc, log, out, err
  : > "$T/log"
  : > "$T/calls"
  : > "$T/untimed"
  if [ -z "${KEEP_PIN:-}" ]; then
    rm -f "$T/pin/current.json"
    local pin='{"sha256":"'${PSHA:-$SHA}'","length":'${PLEN:-$LEN}'}'
    printf '%s\n' "${PIN_RAW-$pin}" > "$T/pin/current.json"
    chmod 0400 "$T/pin/current.json"
  fi
  env PATH="$T/bin:$PATH" LOG="$T/log" CALL_LOG="$T/calls" UNTIMED_LOG="$T/untimed" TS="$T/bin/tailscale" SVC=svc:game DIR="${PDIR:-$T/game}" PIN="$T/pin/current.json" \
    LOCK="$T/lock" WAIT="${PWAIT:-3}" LOCKWAIT="${PLOCKWAIT:-120}" RETRY_SLEEP=0 EXPECT_OWNER="$(id -u)" FAKE_SERVE_FAIL="${FAKE_SERVE_FAIL:-}" \
    FAKE_CLEAR_FAIL="${FAKE_CLEAR_FAIL:-}" FAKE_NOT_RUNNING="${FAKE_NOT_RUNNING:-}" \
    FAKE_SERVE_STATUS_JSON="${FAKE_SERVE_STATUS_JSON-"{}"}" FAKE_SERVE_STATUS_FAIL="${FAKE_SERVE_STATUS_FAIL:-}" \
    RUNTIME_DIRECTORY="$T/run" \
    bash "$SCRIPT" "$1" >"$T/out" 2>"$T/err"
  rc=$?; log=$(cat "$T/log"); err=$(cat "$T/err"); out=$(cat "$T/out")
  [ ! -s "$T/untimed" ] || bad "$1 made tailscale calls without a timeout: $(cat "$T/untimed")"
}
place() { chmod -R u+w "$T/game"; rm -f "$T/game/"*; cp "$T/content" "$T/game/$SHA.html"; chmod 0400 "$T/game/$SHA.html"; }
SERVE="serve --service=svc:game --https=443 --yes $T/game/$SHA.html"
CLR="serve clear svc:game"

place; run verify
[ $rc -eq 0 ] && [ -z "$log" ] && ok || bad "verify absent service: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON='{"Services":{"svc:game":null}}' run verify
[ $rc -eq 0 ] && [ -z "$log" ] && ok || bad "verify null service: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=null run verify
[ $rc -eq 0 ] && [ -z "$log" ] && [[ "$out" == *"verify ok"* ]] && ok || bad "verify null Serve config: rc=$rc log=$log err=$err"

serve_status() {
  jq -cn --argjson handler "$1" \
    '{Services: {"svc:game": {TCP: {"443": {HTTPS: true}}, Web: {"game.example.ts.net:443": {Handlers: {"/": $handler}}}}}}'
}
game_status=$(serve_status "$(jq -cn --arg path "$T/game/$SHA.html" '{Path: $path}')")
FAKE_SERVE_STATUS_JSON="$game_status" run verify
[ $rc -eq 0 ] && [ -z "$log" ] && [[ "$out" == *"verify ok"* ]] && ok || bad "verify pinned mapping: rc=$rc log=$log err=$err"

PDIR="$T/game/" FAKE_SERVE_STATUS_JSON="$game_status" run verify
[ $rc -eq 0 ] && [ -z "$log" ] && ok || bad "verify directory with trailing slash: rc=$rc log=$log err=$err"

FAKE_NOT_RUNNING=1 FAKE_SERVE_STATUS_JSON="$game_status" run verify
[ $rc -eq 1 ] && [ -z "$log" ] && [[ "$err" == *"tailnet DNS suffix is unavailable"* ]] && ok \
  || bad "verify with no tailnet DNS suffix: rc=$rc log=$log err=$err"

expected_calls="serve status --json"$'\n'"$CLR"
FAKE_NOT_RUNNING=1 FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:game"].TCP["443"] = {HTTP: true}' <<< "$game_status") run verify
calls=$(cat "$T/calls")
[ $rc -eq 1 ] && [ "$calls" = "$expected_calls" ] && ok \
  || bad "verify plain HTTP without DNS suffix: rc=$rc calls=$calls err=$err"

FAKE_NOT_RUNNING=1 FAKE_SERVE_STATUS_JSON=$(serve_status '{"Path":"/another.html"}') run verify
calls=$(cat "$T/calls")
[ $rc -eq 1 ] && [ "$calls" = "$expected_calls" ] && ok \
  || bad "verify wrong file without DNS suffix: rc=$rc calls=$calls err=$err"

FAKE_NOT_RUNNING=1 FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:game"].Web |= with_entries(.key = "game.example.ts.net:8443")' <<< "$game_status") run verify
calls=$(cat "$T/calls")
[ $rc -eq 1 ] && [ "$calls" = "$expected_calls" ] && ok \
  || bad "verify wrong Web port without DNS suffix: rc=$rc calls=$calls err=$err"

FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:game"].TCP["8443"] = {HTTPS: true}' <<< "$game_status") run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify extra TCP port: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:game"].TCP["443"] = {HTTP: true}' <<< "$game_status") run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify plain HTTP on 443: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(serve_status '{"Path":"/another.html"}') run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify wrong mapping: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(serve_status '{"Proxy":"http://127.0.0.1:8080/"}') run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify proxy mapping: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(serve_status '{"Text":"hello"}') run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify text mapping: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:game"].Web = []' <<< "$game_status") run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify malformed mapping: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:game"].Web |= with_entries(.key = "game.other.ts.net:443")' <<< "$game_status") run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify wrong service host: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:game"].Web |= . + {"other.example.ts.net:443": .["game.example.ts.net:443"]}' <<< "$game_status") run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify additional host with the pinned file: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:game"].Tun = true' <<< "$game_status") run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify unexpected Tun field: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:game"].Web["game.example.ts.net:443"].Extra = true' <<< "$game_status") run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify unexpected Web field: rc=$rc log=$log err=$err"

FAKE_SERVE_STATUS_JSON=$(jq -c '.Services["svc:other"] = {Tun: true}' <<< "$game_status") run verify
[ $rc -eq 0 ] && [ -z "$log" ] && [[ "$out" == *"verify ok"* ]] && ok || bad "verify ignores other services: rc=$rc log=$log err=$err"

# Exact allow-list (Tailscale ipn ServeConfig structs, 1.90.9 and 1.104.x): map key sets are exact,
# and only documented struct fields at their zero value may appear beside the expected ones.
G='def g: .Services["svc:game"]; def h: g.Web["game.example.ts.net:443"].Handlers["/"];'
mutated() { jq -c "$G $1" <<< "$game_status"; }
reject() { # reject <name> <serve status json>
  FAKE_SERVE_STATUS_JSON=$2 run verify
  [ $rc -eq 1 ] && [ "$log" = "$CLR" ] && ok || bad "verify must clear, $1: rc=$rc log=$log err=$err"
}
accept() { # accept <name> <serve status json>
  FAKE_SERVE_STATUS_JSON=$2 run verify
  [ $rc -eq 0 ] && [ -z "$log" ] && [[ "$out" == *"verify ok"* ]] && ok || bad "verify must accept, $1: rc=$rc log=$log err=$err"
}
reject "extra empty TCP port" "$(mutated 'g.TCP["8443"] = {}')"
reject "extra null TCP port" "$(mutated 'g.TCP["8443"] = null')"
reject "extra empty handler" "$(mutated 'g.Web[].Handlers["/extra"] = {}')"
reject "extra handler with the pinned file" "$(mutated 'g.Web[].Handlers["/extra"] = {Path: "'"$T/game/$SHA.html"'"}')"
reject "extra empty Web host" "$(mutated 'g.Web["other.example.ts.net:443"] = {}')"
reject "handler with Proxy" "$(mutated 'h.Proxy = "http://127.0.0.1:8080"')"
reject "handler with Text" "$(mutated 'h.Text = "hello"')"
reject "handler with Redirect" "$(mutated 'h.Redirect = "https://example.com/"')"
reject "handler with AcceptAppCaps" "$(mutated 'h.AcceptAppCaps = ["example.com/cap/x"]')"
reject "handler with an unknown empty field" "$(mutated 'h.Extra = ""')"
reject "handler Proxy false" "$(mutated 'h.Proxy = false')"
reject "handler Path not a string" "$(mutated 'h.Path = ["'"$T/game/$SHA.html"'"]')"
reject "null handler" "$(mutated 'g.Web[].Handlers["/"] = null')"
reject "null Handlers" "$(mutated 'g.Web[].Handlers = null')"
reject "Handlers array" "$(mutated 'g.Web[].Handlers = []')"
reject "TCP array" "$(mutated 'g.TCP = []')"
reject "TCP missing" "$(mutated 'g |= del(.TCP)')"
reject "HTTPS 1" "$(mutated 'g.TCP["443"].HTTPS = 1')"
reject "HTTP beside HTTPS" "$(mutated 'g.TCP["443"].HTTP = true')"
reject "TCPForward set" "$(mutated 'g.TCP["443"].TCPForward = "127.0.0.1:80"')"
reject "TerminateTLS set" "$(mutated 'g.TCP["443"].TerminateTLS = "game.example.ts.net"')"
reject "ProxyProtocol 1" "$(mutated 'g.TCP["443"].ProxyProtocol = 1')"
reject "ProxyProtocol false" "$(mutated 'g.TCP["443"].ProxyProtocol = false')"
reject "Tun 0" "$(mutated 'g.Tun = 0')"
reject "Tun empty string" "$(mutated 'g.Tun = ""')"
reject "AllowFunnel inside the service" "$(mutated 'g.AllowFunnel = {}')"
reject "Funnel inside the service" "$(mutated 'g.Funnel = true')"
# jq keeps the last of two equal keys, so these would pass a parse-then-compare check.
file_json=$(jq -cn --arg f "$T/game/$SHA.html" '$f')
svc_ok='{"TCP":{"443":{"HTTPS":true}},"Web":{"game.example.ts.net:443":{"Handlers":{"/":{"Path":'"$file_json"'}}}}}'
reject "duplicate handler key" '{"Services":{"svc:game":{"TCP":{"443":{"HTTPS":true}},"Web":{"game.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8080"},"/":{"Path":'"$file_json"'}}}}}}}'
reject "duplicate TCP port key" '{"Services":{"svc:game":{"TCP":{"443":{"HTTP":true},"443":{"HTTPS":true}},"Web":{"game.example.ts.net:443":{"Handlers":{"/":{"Path":'"$file_json"'}}}}}}}'
reject "duplicate service key" '{"Services":{"svc:game":{"TCP":{"443":{"HTTP":true}}},"svc:game":'"$svc_ok"'}}'
reject "duplicate Services key" '{"Services":{"svc:game":{"Tun":true}},"Services":{"svc:game":'"$svc_ok"'}}'
reject "two JSON values" "$game_status"$'\n''{}'
reject "two JSON values, the pinned mapping last" 'null'$'\n'"$game_status"
reject "repeated key with a sibling between" '{"Services":{"svc:game":{"TCP":{"443":{"HTTP":true}},"Web":{"game.example.ts.net:443":{"Handlers":{"/":{"Path":'"$file_json"'}}}},"TCP":{"443":{"HTTPS":true}}}}}'
reject "repeated scalar key" '{"Services":{"svc:game":{"TCP":{"443":{"HTTPS":true}},"Web":{"game.example.ts.net:443":{"Handlers":{"/":{"Path":"/bad","Path":'"$file_json"'}}}}}}}'
reject "repeated key after an empty object" '{"Services":{"svc:game":{"TCP":{"443":{},"443":{"HTTPS":true}},"Web":{"game.example.ts.net:443":{"Handlers":{"/":{"Path":'"$file_json"'}}}}}}}'
reject "repeated key spelled with an escape" '{"Services":{"svc:game":{"TCP":{"443":{"HTTPS":true}},"Web":{"game.example.ts.net:443":{"Handlers":{"\u002f":{"Text":"x"},"/":{"Path":'"$file_json"'}}}}}}}'
reject "HTTPS false" "$(mutated 'g.TCP["443"].HTTPS = false')"
reject "Path missing" "$(mutated 'h |= del(.Path)')"
reject "Proxy null" "$(mutated 'h.Proxy = null')"
reject "Tun null" "$(mutated 'g.Tun = null')"
reject "AcceptAppCaps object" "$(mutated 'h.AcceptAppCaps = {}')"
reject "ProxyProtocol string" "$(mutated 'g.TCP["443"].ProxyProtocol = "0"')"
reject "Serve status is an array" '[]'
reject "Services is an array" '{"Services":[]}'
for bad_json in '{broken' "$game_status garbage"; do
  FAKE_SERVE_STATUS_JSON=$bad_json run verify
  [ $rc -eq 0 ] && [ -z "$log" ] && [[ "$out" == *"Serve status unavailable"* ]] && ok \
    || bad "verify treats unparseable status as unavailable: rc=$rc log=$log out=$out err=$err"
done
accept "arrays and empty containers elsewhere" "$(mutated '.Services["svc:other"] = {Web: {"x.example.ts.net:443": {Handlers: {"/": {AcceptAppCaps: ["a", "b"]}, "/e": {}}}}, Tun: false} | .Foreground = {"a": {TCP: {}}, "b": {TCP: {}}}')"
accept "real 1.90.9 serve status" "$(jq -c --arg f "$T/game/$SHA.html" '.Services["svc:game"].Web[].Handlers["/"].Path = $f' "$FIXTURE")"
accept "reordered fields" "$(mutated 'g = {Web: g.Web, TCP: g.TCP}')"
accept "documented zero-valued fields" "$(mutated 'g.Tun = false | g.TCP["443"] += {HTTP: false, TCPForward: "", TerminateTLS: "", ProxyProtocol: 0}
  | h += {Proxy: "", Text: "", Redirect: "", AcceptAppCaps: []}')"
accept "null AcceptAppCaps" "$(mutated 'h.AcceptAppCaps = null')"
accept "equal keys in different objects" "$(mutated '.Services["svc:other"] = {Web: {"game.example.ts.net:443": {Handlers: {"/": {Text: "x"}}}}}')"

for miss in 1 2; do
  FAKE_SERVE_STATUS_FAIL=1 run verify
  [ $rc -eq 0 ] && [ -z "$log" ] && [[ "$out" == *"Serve status unavailable"* ]] && ok \
    || bad "verify status miss $miss: rc=$rc log=$log out=$out err=$err"
done
for miss in 3 4; do
  FAKE_SERVE_STATUS_FAIL=1 run verify
  [ $rc -eq 1 ] && [ -z "$log" ] && [[ "$err" == *"Serve status unavailable"* ]] && ok \
    || bad "verify status miss $miss must alert without clearing: rc=$rc log=$log err=$err"
done
FAKE_SERVE_STATUS_JSON="$game_status" run verify
[ $rc -eq 0 ] && [ -z "$log" ] && [[ "$out" == *"verify ok"* ]] && ok || bad "verify recovers: rc=$rc log=$log err=$err"
FAKE_SERVE_STATUS_FAIL=1 run verify
[ $rc -eq 0 ] && [ -z "$log" ] && [[ "$out" == *"Serve status unavailable"* ]] && ok \
  || bad "verify first miss after recovery: rc=$rc log=$log out=$out err=$err"
FAKE_SERVE_STATUS_JSON=null run verify
VERIFY_STATUS_FAILURE_THRESHOLD=1 FAKE_SERVE_STATUS_JSON='' run verify
[ $rc -eq 1 ] && [ -z "$log" ] && [[ "$err" == *"Serve status unavailable"* ]] && ok \
  || bad "verify custom threshold with empty status: rc=$rc log=$log err=$err"

run boot
[ $rc -eq 0 ] && [ "$log" = "$CLR"$'\n'"$SERVE" ] && ok || bad "boot: clear then serve: rc=$rc log=$log"

# live: only the exact mapping at this moment is a success, and it never changes anything.
FAKE_SERVE_STATUS_JSON="$game_status" run live
[ $rc -eq 0 ] && [ -z "$log" ] && [[ "$out" == *"live ok"* ]] && ok || bad "live, exact mapping: rc=$rc log=$log err=$err"
not_live() { # not_live <name>: the run before must have failed without a change
  [ $rc -eq 1 ] && [ -z "$log" ] && ok || bad "live, $1: rc=$rc log=$log out=$out err=$err"
}
FAKE_SERVE_STATUS_JSON='{}' run live; not_live "nothing mapped"
FAKE_SERVE_STATUS_JSON=null run live; not_live "no Serve config"
FAKE_SERVE_STATUS_FAIL=1 run live; not_live "status unavailable"
FAKE_SERVE_STATUS_JSON='{broken' run live; not_live "status unparseable"
FAKE_SERVE_STATUS_JSON=$(serve_status '{"Path":"/another.html"}') run live; not_live "another file"
FAKE_NOT_RUNNING=1 FAKE_SERVE_STATUS_JSON="$game_status" run live; not_live "no DNS suffix"
PIN_RAW='' FAKE_SERVE_STATUS_JSON="$game_status" run live; not_live "damaged pin"

run stop
[ $rc -eq 0 ] && [ "$log" = "$CLR" ] && ok || bad "stop clears only: rc=$rc log=$log"
FAKE_NOT_RUNNING=1 run stop
[ $rc -eq 0 ] && [ "$log" = "$CLR" ] && ok || bad "stop does not wait for Running: rc=$rc log=$log"
FAKE_CLEAR_FAIL=1 run stop
[ $rc -ne 0 ] && ok || bad "stop with a failed clear must fail"

SERVICE_RESULT=success run stop-post
[ $rc -eq 0 ] && [ ! -s "$T/calls" ] && ok || bad "stop-post after success: rc=$rc calls=$(cat "$T/calls") err=$err"
SERVICE_RESULT=exit-code run stop-post
[ $rc -eq 0 ] && [ "$log" = "$CLR" ] && ok || bad "stop-post after failure: rc=$rc log=$log err=$err"
run stop-post
[ $rc -eq 0 ] && [ "$log" = "$CLR" ] && ok || bad "stop-post with SERVICE_RESULT unset: rc=$rc log=$log err=$err"
SERVICE_RESULT=exit-code FAKE_CLEAR_FAIL=1 run stop-post
[ $rc -ne 0 ] && [ "$log" = "$CLR"$'\n'"$CLR"$'\n'"$CLR" ] && [[ "$err" == *"CLEAR FAILED"* ]] && ok \
  || bad "stop-post after a failed clear: rc=$rc log=$log err=$err"

chmod -R u+w "$T/game"; rm -f "$T/game/"*; run verify
[ $rc -ne 0 ] && [ "$log" = "$CLR" ] && ok || bad "missing: rc=$rc log=$log"

place; chmod u+w "$T/game/$SHA.html"; printf 'X' >> "$T/game/$SHA.html"; chmod 0400 "$T/game/$SHA.html"; run verify
[ $rc -ne 0 ] && [ "$log" = "$CLR" ] && ok || bad "length change: rc=$rc log=$log"

place; chmod u+w "$T/game/$SHA.html"; printf 'jello game\n' > "$T/game/$SHA.html"; chmod 0400 "$T/game/$SHA.html"; run verify
[ $rc -ne 0 ] && [ "$log" = "$CLR" ] && ok || bad "byte flip: rc=$rc log=$log"

chmod -R u+w "$T/game"; rm -f "$T/game/"*; ln -s "$T/content" "$T/game/$SHA.html"; run verify
[ $rc -ne 0 ] && [ "$log" = "$CLR" ] && ok || bad "symlink: rc=$rc log=$log"

place; chmod 0444 "$T/game/$SHA.html"; run verify
[ $rc -ne 0 ] && [ "$log" = "$CLR" ] && case "$err" in *"mode 0400"*) true;; *) false;; esac && ok || bad "mode 0444 refused: rc=$rc log=$log err=$err"

place; chmod 0755 "$T/game"
run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && [[ "$err" == *"directory must be root-owned mode 0700"* ]] && ok || bad "verify directory mode 0755: rc=$rc log=$log err=$err"
run boot
[ $rc -eq 1 ] && [ "$log" = "$CLR"$'\n'"$CLR" ] && [[ "$err" == *"directory must be root-owned mode 0700"* ]] && ok || bad "boot directory mode 0755: rc=$rc log=$log err=$err"
chmod 0700 "$T/game"

mv "$T/game" "$T/real-game"
ln -s "$T/real-game" "$T/game"
run verify
[ $rc -eq 1 ] && [ "$log" = "$CLR" ] && [[ "$err" == *"directory is a symlink"* ]] && ok || bad "verify symlink directory: rc=$rc log=$log err=$err"
run boot
[ $rc -eq 1 ] && [ "$log" = "$CLR"$'\n'"$CLR" ] && [[ "$err" == *"directory is a symlink"* ]] && ok || bad "boot symlink directory: rc=$rc log=$log err=$err"
rm "$T/game"
mv "$T/real-game" "$T/game"

place; FAKE_SERVE_FAIL=1 run boot
[ $rc -ne 0 ] && [ "$log" = "$CLR"$'\n'"$SERVE"$'\n'"$SERVE"$'\n'"$SERVE"$'\n'"$CLR" ] && ok \
  || bad "serve failure: 3 attempts, then clear: rc=$rc log=$log"

place; chmod u+w "$T/game/$SHA.html"; printf 'jello game\n' > "$T/game/$SHA.html"; chmod 0400 "$T/game/$SHA.html"; FAKE_CLEAR_FAIL=1 run verify
[ $rc -ne 0 ] && case "$err" in *"CLEAR FAILED"*) true;; *) false;; esac && case "$err" in *"cleared"*) false;; *) true;; esac && ok \
  || bad "failed clear is reported, not claimed: rc=$rc err=$err"

place; FAKE_NOT_RUNNING=1 PWAIT=2 run boot
[ $rc -ne 0 ] && [ "$log" = "$CLR" ] && case "$err" in *"svc:game cleared"*) true;; *) false;; esac && ok \
  || bad "not Running: never serves, clears, fails: rc=$rc log=$log err=$err"

FAKE_CLEAR_FAIL=1 FAKE_NOT_RUNNING=1 PWAIT=1 run boot
[ $rc -ne 0 ] && case "$err" in *"CLEAR FAILED"*) true;; *) false;; esac && ok \
  || bad "not Running: failed clear is reported: rc=$rc err=$err"

place; PSHA=abc run verify
[ $rc -ne 0 ] && [ "$log" = "$CLR" ] && ok || bad "short pin: rc=$rc log=$log"
place; PSHA=$(printf '%s' "$SHA" | tr 'a-f' 'A-F') run verify
[ $rc -ne 0 ] && ok || bad "uppercase pin must be refused"

# The pin file: strict, root only, and no fallback when it is missing or damaged.
pin_ok='"sha256":"'$SHA'","length":'$LEN
bad_pin() { # bad_pin <name> <content>
  local m
  for m in verify boot; do
    place; PIN_RAW=$2 run $m
    [ $rc -eq 1 ] && [ "$log" = "$CLR" ] && [[ "$err" == *"pin file is malformed"* ]] && ok || bad "$m, pin with $1: rc=$rc log=$log err=$err"
  done
}
bad_pin "no content" ''
bad_pin "broken JSON" '{"sha256":'
bad_pin "an unknown field" "{$pin_ok,\"path\":\"/x\"}"
bad_pin "a repeated key" "{\"length\":1,$pin_ok}"
bad_pin "two values" "{$pin_ok}{$pin_ok}"
bad_pin "no length" '{"sha256":"'$SHA'"}'
bad_pin "a string length" '{"sha256":"'$SHA'","length":"'$LEN'"}'
bad_pin "a zero length" '{"sha256":"'$SHA'","length":0}'
bad_pin "a fractional length" '{"sha256":"'$SHA'","length":1.5}'
bad_pin "a newline after the checksum" '{"sha256":"'$SHA'\n","length":'$LEN'}'
bad_pin "an array" "[{$pin_ok}]"
bad_pin "too much content" "{$pin_ok}$(printf '%5000s' '')"
keep_pin() { # keep_pin <name> <expected error>: the pin file as the test left it
  place; KEEP_PIN=1 run boot
  [ $rc -eq 1 ] && [ "$log" = "$CLR" ] && [[ "$err" == *"$2"* ]] && ok || bad "pin $1: rc=$rc log=$log err=$err"
}
place; run verify
rm -f "$T/pin/current.json"; keep_pin missing "pin file missing"
printf '{%s}\n' "$pin_ok" > "$T/pin/elsewhere"; chmod 0400 "$T/pin/elsewhere"
ln -s "$T/pin/elsewhere" "$T/pin/current.json"; keep_pin symlink "pin file is a symlink"; rm -f "$T/pin/current.json"
cp "$T/pin/elsewhere" "$T/pin/current.json"; chmod 0644 "$T/pin/current.json"; keep_pin "mode 0644" "mode 0400"
chmod 0400 "$T/pin/current.json"; chmod 0755 "$T/pin"; keep_pin "directory 0755" "pin directory must be root-owned mode 0700"; chmod 0700 "$T/pin"
place; KEEP_PIN=1 run boot
[ $rc -eq 0 ] && [ "$log" = "$CLR"$'\n'"$SERVE" ] && ok || bad "the same pin file, repaired: rc=$rc log=$log err=$err"

place; run bogus
[ $rc -eq 2 ] && [ -z "$log" ] && ok || bad "unknown mode: rc=$rc log=$log"

place; FAKE_NOT_RUNNING=1 PWAIT=2 run verify
[ $rc -eq 0 ] && [ -z "$log" ] && ok || bad "verify while not Running, valid file: no change: rc=$rc log=$log"
place; chmod u+w "$T/game/$SHA.html"; printf 'jello game\n' > "$T/game/$SHA.html"; chmod 0400 "$T/game/$SHA.html"; FAKE_NOT_RUNNING=1 PWAIT=2 run verify
[ $rc -ne 0 ] && [ "$log" = "$CLR" ] && ok || bad "verify while not Running, bad file: still revoked: rc=$rc log=$log"

# the lock serialises writers: while it is held a run never reaches tailscale, and gives up
place; exec 8>"$T/lock"; flock 8
PLOCKWAIT=1 run boot
[ $rc -ne 0 ] && [ -z "$log" ] && case "$err" in *"lock busy"*) true;; *) false;; esac && ok || bad "held lock blocks: rc=$rc log=$log err=$err"
exec 8>&-
place; run boot
[ $rc -eq 0 ] && ok || bad "released lock: rc=$rc"

for m in verify boot stop; do place; run $m; case "$log" in *reset*) bad "$m called a reset";; *) ok;; esac; done
echo "svc-game tests: $pass passed, $failn failed"
[ $failn -eq 0 ]
