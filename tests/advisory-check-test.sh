#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="${REPO_ROOT}/scripts/advisory-check.sh"
FIXTURES="${REPO_ROOT}/tests/fixtures/advisory-check"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local label="$3"
  if [[ "$expected" != "$actual" ]]; then
    fail "${label}: expected '${expected}', got '${actual}'"
  fi
}

run_case() {
  local state_dir="$1"
  shift
  local rc=0
  bash "$SCRIPT" --state-dir "$state_dir" --host "test-host" "$@" || rc=$?
  printf '%s' "$rc"
}

# 1. Running version inside range (also checks numeric month 10 >= 2) -> exit 10 (findings) + finding.
d1="$(mktemp -d)"
touch "${d1}/advisory-clean" # pre-existing clean stamp must be removed on finding
rc="$(run_case "$d1" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-valid.json")"
assert_eq "10" "$rc" "in-range exit code"
assert_eq "true" "$(jq -r '.fetch_ok' "${d1}/status.json")" "in-range fetch_ok"
assert_eq "test-host" "$(jq -r '.host' "${d1}/status.json")" "in-range host"
assert_eq "2025.10.0" "$(jq -r '.ha_version' "${d1}/status.json")" "in-range ha_version"
assert_eq "1" "$(jq '.findings | length' "${d1}/status.json")" "in-range finding count"
assert_eq "home-assistant" "$(jq -r '.findings[0].source' "${d1}/status.json")" "in-range source"
assert_eq "example_core_advisory.markdown" "$(jq -r '.findings[0].id' "${d1}/status.json")" "in-range id"
assert_eq "2025.11.0" "$(jq -r '.findings[0].fixed_in' "${d1}/status.json")" "in-range fixed_in"
assert_eq "https://alerts.home-assistant.io/alerts/example_core_advisory/" "$(jq -r '.findings[0].url' "${d1}/status.json")" "in-range url"
[[ -f "${d1}/advisory-ok" ]] || fail "in-range should touch advisory-ok"
[[ ! -e "${d1}/advisory-clean" ]] || fail "in-range should remove advisory-clean"

# 2. Running version equal to min (inclusive) -> exit 10 (findings) + finding.
d2="$(mktemp -d)"
rc="$(run_case "$d2" --ha-version "2025.2.0" --input-file "${FIXTURES}/alerts-valid.json")"
assert_eq "10" "$rc" "min-boundary exit code"
assert_eq "1" "$(jq '.findings | length' "${d2}/status.json")" "min-boundary finding count"

# 3. Running version equal to resolved_in_version (exclusive) -> exit 0 + no finding.
d3="$(mktemp -d)"
rc="$(run_case "$d3" --ha-version "2025.11.0" --input-file "${FIXTURES}/alerts-valid.json")"
assert_eq "0" "$rc" "resolved version exit code"
assert_eq "true" "$(jq -r '.fetch_ok' "${d3}/status.json")" "resolved version fetch_ok"
assert_eq "0" "$(jq '.findings | length' "${d3}/status.json")" "resolved version finding count"
[[ -f "${d3}/advisory-ok" ]] || fail "resolved version should touch advisory-ok"
[[ -f "${d3}/advisory-clean" ]] || fail "resolved version should touch advisory-clean"

# 4. Alert using max without resolved_in_version -> finding below max, clean at max.
d4a="$(mktemp -d)"
rc="$(run_case "$d4a" --ha-version "2024.5.0" --input-file "${FIXTURES}/alerts-valid.json")"
assert_eq "10" "$rc" "max-only in-range exit code"
assert_eq "example_max_only.markdown" "$(jq -r '.findings[0].id' "${d4a}/status.json")" "max-only id"
assert_eq "2024.7.0" "$(jq -r '.findings[0].fixed_in' "${d4a}/status.json")" "max-only fixed_in"

d4b="$(mktemp -d)"
rc="$(run_case "$d4b" --ha-version "2024.7.0" --input-file "${FIXTURES}/alerts-valid.json")"
assert_eq "0" "$rc" "max-only boundary exit code"
assert_eq "0" "$(jq '.findings | length' "${d4b}/status.json")" "max-only boundary finding count"

# 5. No homeassistant range (absent, null, or empty object) -> exit 0 + no finding.
d5="$(mktemp -d)"
rc="$(run_case "$d5" --ha-version "2025.5.0" --input-file "${FIXTURES}/alerts-integration-only.json")"
assert_eq "0" "$rc" "no-ha-range exit code"
assert_eq "true" "$(jq -r '.fetch_ok' "${d5}/status.json")" "no-ha-range fetch_ok"
assert_eq "0" "$(jq '.findings | length' "${d5}/status.json")" "no-ha-range finding count"
# Rangeless alerts are listed under "unranged" (non-blocking), never as findings. Only
# alerts relevant to this host are listed: example_pkg is not declared here, so the
# first entry is left out; the two with no integrations are listed.
assert_eq "integration_null_ha.markdown,integration_empty_ha.markdown" \
  "$(jq -r '[.unranged[].id] | join(",")' "${d5}/status.json")" "no-ha-range unranged ids"
[[ -f "${d5}/advisory-clean" ]] || fail "no-ha-range should still touch advisory-clean"

# 5b. A rangeless alert for a declared integration is listed (with its fields) but
#     changes neither the findings nor the exit status or stamps.
d5b="$(mktemp -d)"
rc="$(run_case "$d5b" --ha-version "2025.5.0" --components "example_pkg" --input-file "${FIXTURES}/alerts-integration-only.json")"
assert_eq "0" "$rc" "unranged declared exit code"
assert_eq "0" "$(jq '.findings | length' "${d5b}/status.json")" "unranged declared finding count"
assert_eq "3" "$(jq '.unranged | length' "${d5b}/status.json")" "unranged declared count"
assert_eq '{"source":"home-assistant","id":"integration_without_ha.markdown","title":"Integration notice with no homeassistant key","url":"https://alerts.home-assistant.io/alerts/integration_without_ha/","integrations":["example_pkg"]}' \
  "$(jq -c '.unranged[0]' "${d5b}/status.json")" "unranged entry fields"
[[ -f "${d5b}/advisory-ok" ]] || fail "unranged declared should touch advisory-ok"
[[ -f "${d5b}/advisory-clean" ]] || fail "unranged declared should touch advisory-clean"

# 5c. Unranged entries sit beside real findings without changing them.
d5c="$(mktemp -d)"
cat "${FIXTURES}/alerts-valid.json" "${FIXTURES}/alerts-integration-only.json" | jq -s 'add' > "${d5c}/mixed.json"
rc="$(run_case "$d5c" --ha-version "2025.10.0" --components "example_pkg" --input-file "${d5c}/mixed.json")"
assert_eq "10" "$rc" "mixed exit code"
assert_eq "example_core_advisory.markdown" "$(jq -r '[.findings[].id] | join(",")' "${d5c}/status.json")" "mixed findings"
assert_eq "3" "$(jq '.unranged | length' "${d5c}/status.json")" "mixed unranged count"

# 6. Malformed JSON -> exit 2, fetch_ok=false, no advisory-ok stamp.
d6="$(mktemp -d)"
rc="$(run_case "$d6" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-malformed.json")"
assert_eq "2" "$rc" "malformed JSON exit code"
assert_eq "false" "$(jq -r '.fetch_ok' "${d6}/status.json")" "malformed JSON fetch_ok"
assert_eq "0" "$(jq '.findings | length' "${d6}/status.json")" "malformed JSON finding count"
assert_eq "[]" "$(jq -c '.unranged' "${d6}/status.json")" "malformed JSON unranged"
[[ ! -e "${d6}/advisory-ok" ]] || fail "malformed JSON must not touch advisory-ok"

# 7. Non-array JSON object -> exit 2, fetch_ok=false.
d7="$(mktemp -d)"
printf '{"error":"unexpected"}\n' > "${d7}/not-array.json"
rc="$(run_case "$d7" --ha-version "2025.10.0" --input-file "${d7}/not-array.json")"
assert_eq "2" "$rc" "non-array JSON exit code"
assert_eq "false" "$(jq -r '.fetch_ok' "${d7}/status.json")" "non-array JSON fetch_ok"

# 8. Empty array -> an error (a real feed always holds alerts): exit 2, fetch_ok=false,
#    no stamps.
d8="$(mktemp -d)"
rc="$(run_case "$d8" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-empty.json" 2> /dev/null)"
assert_eq "2" "$rc" "empty array exit code"
assert_eq "false" "$(jq -r '.fetch_ok' "${d8}/status.json")" "empty array fetch_ok"
[[ ! -e "${d8}/advisory-ok" ]] || fail "empty array must not touch advisory-ok"
[[ ! -e "${d8}/advisory-clean" ]] || fail "empty array must not touch advisory-clean"

# 9. No HA version (HA disabled on host) -> exit 0, ha_version=null.
d9="$(mktemp -d)"
rc="$(run_case "$d9")"
assert_eq "0" "$rc" "ha-disabled exit code"
assert_eq "null" "$(jq -r '.ha_version' "${d9}/status.json")" "ha-disabled ha_version"
assert_eq "true" "$(jq -r '.fetch_ok' "${d9}/status.json")" "ha-disabled fetch_ok"
assert_eq "[]" "$(jq -c '.unranged' "${d9}/status.json")" "ha-disabled unranged"

# 10. Integration alerts count only for declared components; core alerts always count.
d10="$(mktemp -d)"
rc="$(run_case "$d10" --ha-version "2025.11.3" --components "roborock,zha" --input-file "${FIXTURES}/alerts-integration-range.json")"
assert_eq "10" "$rc" "core-only exit code"
assert_eq "core_dependency" "$(jq -r '[.findings[].id] | join(",")' "${d10}/status.json")" "core-only findings"
d11="$(mktemp -d)"
rc="$(run_case "$d11" --ha-version "2025.11.3" --components "example_cloud" --input-file "${FIXTURES}/alerts-integration-range.json")"
assert_eq "core_dependency,cloud_service_shutdown" "$(jq -r '[.findings[].id] | join(",")' "${d11}/status.json")" "declared integration findings"
d12="$(mktemp -d)"
rc="$(run_case "$d12" --ha-version "2026.12.2" --components "" --input-file "${FIXTURES}/alerts-integration-range.json")"
assert_eq "0" "$rc" "patched core exit code"

# 11. A feed bound the parser does not understand fails the check (fail closed):
#     exit 2, fetch_ok=false, no fresh stamps, a message naming the value.
d13="$(mktemp -d)"
rc="$(run_case "$d13" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-unparseable-bound.json" 2> "${d13}/stderr")"
assert_eq "2" "$rc" "unparseable bound exit code"
assert_eq "false" "$(jq -r '.fetch_ok' "${d13}/status.json")" "unparseable bound fetch_ok"
[[ ! -e "${d13}/advisory-ok" ]] || fail "unparseable bound must not touch advisory-ok"
[[ ! -e "${d13}/advisory-clean" ]] || fail "unparseable bound must not touch advisory-clean"
grep -q 'unparseable version: 2026.6.0-beta' "${d13}/stderr" || fail "unparseable bound message: $(cat "${d13}/stderr")"

# 11b. An unknown pre-release label ("2026.6.x") is not guessed at; it fails the same way.
d15="$(mktemp -d)"
rc="$(run_case "$d15" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-unknown-prerelease.json" 2> "${d15}/stderr")"
assert_eq "2" "$rc" "unknown pre-release exit code"
assert_eq "false" "$(jq -r '.fetch_ok' "${d15}/status.json")" "unknown pre-release fetch_ok"
[[ ! -e "${d15}/advisory-ok" ]] || fail "unknown pre-release must not touch advisory-ok"
grep -q 'unparseable version: 2026.6.x' "${d15}/stderr" || fail "unknown pre-release message: $(cat "${d15}/stderr")"

# 12. An unparseable running version fails the check the same way.
d14="$(mktemp -d)"
rc="$(run_case "$d14" --ha-version "v2025.10" --input-file "${FIXTURES}/alerts-valid.json" 2> "${d14}/stderr")"
assert_eq "2" "$rc" "unparseable ha-version exit code"
[[ -f "${d14}/status.json" ]] || fail "unparseable ha-version must write status.json"
assert_eq "false" "$(jq -r '.fetch_ok' "${d14}/status.json")" "unparseable ha-version fetch_ok"
[[ ! -e "${d14}/advisory-ok" ]] || fail "unparseable ha-version must not touch advisory-ok"
grep -q 'unparseable version: v2025.10' "${d14}/stderr" || fail "unparseable ha-version message: $(cat "${d14}/stderr")"

# 13. Lower bound: min, falling back to affected_from_version when min is absent
#     (the live feed carries both, equal). Below the bound -> not affected.
lb() {
  local d rc
  d="$(mktemp -d)"
  rc="$(run_case "$d" --ha-version "$1" --components "bmw_connected_drive" --input-file "${FIXTURES}/alerts-lower-bound-keys.json")"
  printf '%s %s' "$rc" "$(jq -r '[.findings[].id] | join(",")' "${d}/status.json")"
}
assert_eq "10 live_shape" "$(lb 2025.1.0)" "lower bound below affected_from_version"
assert_eq "10 live_shape,affected_only_open,affected_only_ranged" "$(lb 2025.4.0)" "lower bound inside both ranges"
assert_eq "10 live_shape,affected_only_open" "$(lb 2025.7.0)" "lower bound past the fix version"
assert_eq "0 " "$(lb 2023.12.0)" "below every lower bound"

# 14. Feed schema changes fail closed (exit 2, fetch_ok=false, no fresh stamps), never
#     "rangeless" or "no match". Each feed is one alert; running 2025.10.0.
fails_closed() {
  # Optional third argument: a substring the error message must contain, so the
  # case fails for its own reason and not an earlier one.
  local label="$1" feed="$2" want="${3:-}" d rc
  d="$(mktemp -d)"
  printf '%s\n' "$feed" > "${d}/feed.json"
  rc="$(run_case "$d" --ha-version "2025.10.0" --components "zha" --input-file "${d}/feed.json" 2> "${d}/stderr")"
  assert_eq "2" "$rc" "${label} exit code"
  assert_eq "false" "$(jq -r '.fetch_ok' "${d}/status.json")" "${label} fetch_ok"
  [[ ! -e "${d}/advisory-ok" ]] || fail "${label} must not touch advisory-ok"
  [[ ! -e "${d}/advisory-clean" ]] || fail "${label} must not touch advisory-clean"
  if [[ -n "$want" ]]; then
    grep -qF -- "$want" "${d}/stderr" || fail "${label} message: want '${want}', got: $(cat "${d}/stderr")"
  fi
}
# Every inline alert carries valid id/title/alert_url so it fails only for the
# shape under test.
base='"title":"t","alert_url":"https://alerts.home-assistant.io/alerts/a/"'
core="${base}"',"integrations":[{"package":"homeassistant"}]'
fails_closed "string range" '[{"id":"a",'"$core"',"homeassistant":"<2026.1.0"}]'
fails_closed "array range" '[{"id":"a",'"$core"',"homeassistant":["2025.1.0","2026.1.0"]}]'
fails_closed "numeric bound" '[{"id":"a",'"$core"',"homeassistant":{"package":"homeassistant","min":2025.1}}]'
fails_closed "object bound" '[{"id":"a",'"$core"',"homeassistant":{"package":"homeassistant","max":{"v":"2026.1.0"}}}]'
fails_closed "empty-string bound" '[{"id":"a",'"$core"',"homeassistant":{"package":"homeassistant","min":"","max":""}}]'
# An integration entry without a non-empty string package (field renamed).
fails_closed "renamed package field" '[{"id":"a",'"$base"',"integrations":[{"domain":"zha"}],"homeassistant":{"package":"homeassistant","min":"2024.1.0"}}]'
fails_closed "non-array integrations" '[{"id":"a",'"$base"',"integrations":"zha","homeassistant":{"package":"homeassistant","min":"2024.1.0"}}]'
# Every bound is parsed before the comparison: below min, the unparseable upper bound
# still fails; an unparseable secondary key fails even when the primary one parses.
fails_closed "unparseable upper below min" '[{"id":"a",'"$core"',"homeassistant":{"package":"homeassistant","min":"2026.1.0","resolved_in_version":"2026.6.0-beta"}}]'
fails_closed "unparseable secondary lower" '[{"id":"a",'"$core"',"homeassistant":{"package":"homeassistant","min":"2024.1.0","affected_from_version":"garbage"}}]'
fails_closed "unparseable secondary upper" '[{"id":"a",'"$core"',"homeassistant":{"package":"homeassistant","min":"2024.1.0","resolved_in_version":"2026.1.0","max":"later"}}]'
# A bound key the script does not know (a renamed field) and an inverted or empty
# range (lower >= upper) fail closed rather than reading as "unranged" or "clean".
fails_closed "unknown bound key" '[{"id":"a",'"$core"',"homeassistant":{"package":"homeassistant","fixed_in":"2026.1.0"}}]'
fails_closed "inverted range" '[{"id":"a",'"$core"',"homeassistant":{"package":"homeassistant","min":"2026.1.0","resolved_in_version":"2025.1.0"}}]'
fails_closed "empty range" '[{"id":"a",'"$core"',"homeassistant":{"package":"homeassistant","min":"2026.1.0","max":"2026.1.0"}}]'
# Top-level keys are allowlisted: a renamed "homeassistant" must not read as unranged.
ranged='"homeassistant":{"package":"homeassistant","min":"2024.1.0"}'
fails_closed "renamed homeassistant key" '[{"id":"a",'"$core"',"home_assistant":{"package":"homeassistant","min":"2024.1.0"}}]' "unknown alert key"
fails_closed "unknown top-level key" '[{"id":"a",'"$core"','"$ranged"',"severity":"high"}]' "unknown alert key"
# A feed with alerts but none carrying a range is a schema change, not "all clear".
fails_closed "no alert ranged" '[{"id":"a",'"$core"'},{"id":"b",'"$core"',"homeassistant":null}]' "no alert carries a homeassistant range"
# A feed must hold at least one alert.
fails_closed "empty array" '[]' "no alerts"
# id, title and alert_url are strings of bounded length; alert_url is on the alerts site.
long="$(printf 'x%.0s' $(seq 1 513))"
fails_closed "numeric id" '[{"id":7,'"$core"','"$ranged"'}]' "id"
fails_closed "missing title" '[{"id":"a","alert_url":"https://alerts.home-assistant.io/alerts/a/","integrations":[{"package":"homeassistant"}],'"$ranged"'}]' "title"
fails_closed "long title" '[{"id":"a","title":"'"$long"'","alert_url":"https://alerts.home-assistant.io/alerts/a/","integrations":[{"package":"homeassistant"}],'"$ranged"'}]' "title"
fails_closed "javascript url" '[{"id":"a","title":"t","alert_url":"javascript:alert(1)","integrations":[{"package":"homeassistant"}],'"$ranged"'}]' "alert_url"
fails_closed "foreign url" '[{"id":"a","title":"t","alert_url":"https://alerts.home-assistant.io.example.net/a/","integrations":[{"package":"homeassistant"}],'"$ranged"'}]' "alert_url"
fails_closed "http url" '[{"id":"a","title":"t","alert_url":"http://alerts.home-assistant.io/alerts/a/","integrations":[{"package":"homeassistant"}],'"$ranged"'}]' "alert_url"
# A blank feed (a newline only) and a 0-byte feed.
fails_closed "blank feed" ''
d14="$(mktemp -d)"
: > "${d14}/empty.json"
rc="$(run_case "$d14" --ha-version "2025.10.0" --input-file "${d14}/empty.json" 2> /dev/null)"
assert_eq "2" "$rc" "truly empty feed exit code"
[[ ! -e "${d14}/advisory-ok" ]] || fail "truly empty feed must not touch advisory-ok"

# 15. On a finding, advisory-clean is removed before advisory-ok is touched: if the
#     removal fails, no fresh advisory-ok may exist beside a stale advisory-clean.
d15b="$(mktemp -d)"
mkdir "${d15b}/advisory-clean" # rm -f cannot remove a directory
rc="$(run_case "$d15b" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-valid.json" 2> /dev/null)"
# An internal failure exits 2 (a failed run, retried by the unit), never 10, which
# the unit treats as success ("findings"); the error path records fetch_ok=false.
assert_eq "2" "$rc" "failed advisory-clean removal exit code"
[[ -f "${d15b}/status.json" ]] || fail "internal error must still write status.json"
assert_eq "false" "$(jq -r '.fetch_ok' "${d15b}/status.json")" "internal error fetch_ok"
[[ ! -e "${d15b}/advisory-ok" ]] || fail "advisory-ok touched before advisory-clean was removed"

# 15b. A failure inside write_status (state directory not writable) exits 2 too.
d15c="$(mktemp -d)"
chmod 0555 "$d15c"
rc="$(run_case "$d15c" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-valid.json" 2> /dev/null)"
chmod 0755 "$d15c"
assert_eq "2" "$rc" "unwritable state directory exit code"

# 16. Pre-release ordering: dev < a < b < rc < release, and numeric within a label.
order() {
  local d rc
  d="$(mktemp -d)"
  printf '%s\n' "[{\"id\":\"o\",\"title\":\"t\",\"alert_url\":\"https://alerts.home-assistant.io/alerts/o/\",\"integrations\":[{\"package\":\"homeassistant\"}],\"homeassistant\":{\"package\":\"homeassistant\",\"min\":\"$2\",\"resolved_in_version\":\"$3\"}}]" > "${d}/feed.json"
  rc="$(run_case "$d" --ha-version "$1" --input-file "${d}/feed.json")"
  printf '%s' "$rc"
}
assert_eq "0" "$(order 2026.2.0.dev20260101 2026.2.0a1 2026.2.0rc1)" "dev below a"
assert_eq "10" "$(order 2026.2.0a1 2026.2.0a1 2026.2.0rc1)" "a at min"
assert_eq "10" "$(order 2026.2.0b3 2026.2.0a1 2026.2.0rc1)" "b inside a..rc"
assert_eq "0" "$(order 2026.2.0rc1 2026.2.0a1 2026.2.0rc1)" "rc at fix"
assert_eq "0" "$(order 2026.2.0 2026.2.0a1 2026.2.0rc1)" "release above rc"
assert_eq "10" "$(order 2026.3.0rc2 2026.3.0rc1 2026.3.0)" "rc below release"
assert_eq "10" "$(order 2026.1.0b2 2026.1.0b2 2026.1.0b10)" "b2 at min"
assert_eq "10" "$(order 2026.1.0b9 2026.1.0b2 2026.1.0b10)" "b9 below b10"
assert_eq "0" "$(order 2026.1.0b10 2026.1.0b2 2026.1.0b10)" "b10 at fix"

# 17. The fetch bounds its size and retries: a stub curl on PATH records its
#     arguments and serves a fixture.
d17="$(mktemp -d)"
mkdir "${d17}/bin"
# The shebang names the running bash: the Nix build sandbox has no /usr/bin/env.
printf '#!%s\n' "$BASH" > "${d17}/bin/curl"
cat >> "${d17}/bin/curl" <<'STUB'
printf '%s\n' "$@" > "${STUB_ARGS}"
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
done
cp "${STUB_FEED}" "$out"
STUB
chmod +x "${d17}/bin/curl"
rc=0
PATH="${d17}/bin:${PATH}" STUB_ARGS="${d17}/args" STUB_FEED="${FIXTURES}/alerts-valid.json" \
  bash "$SCRIPT" --state-dir "$d17" --host "test-host" --ha-version "2025.11.0" --feed-url "https://alerts.home-assistant.io/alerts.json" || rc=$?
assert_eq "0" "$rc" "stub fetch exit code"
args="$(tr '\n' ' ' < "${d17}/args")"
for want in "--max-filesize 5M" "--retry 3" "--retry-connrefused" "--proto =https" "--fail"; do
  [[ " ${args}" == *" ${want} "* ]] || fail "curl arguments lack '${want}': ${args}"
done

# 18. A findings set far above the kernel's per-argument limit (128 KiB) is
#     written to status.json (findings travel by file, not on a command line).
d18="$(mktemp -d)"
jq -n '[range(3000) | {
  id: "big_\(.)", title: ("t" * 400), alert_url: "https://alerts.home-assistant.io/alerts/big_\(.)/",
  integrations: [{package: "homeassistant"}],
  homeassistant: {package: "homeassistant", min: "2024.1.0", resolved_in_version: "2099.1.0"}
}]' > "${d18}/big.json"
rc="$(run_case "$d18" --ha-version "2025.10.0" --input-file "${d18}/big.json" 2> "${d18}/stderr")"
assert_eq "10" "$rc" "large findings exit code"
assert_eq "3000" "$(jq '.findings | length' "${d18}/status.json")" "large findings count"
assert_eq "true" "$(jq -r '.fetch_ok' "${d18}/status.json")" "large findings fetch_ok"

# Stubs for the error-path tests: wrap one command on PATH. The shebang names the
# running bash (the Nix build sandbox has no /usr/bin/env).
stub_dir() {
  local d="$1"
  mkdir -p "${d}/bin"
  printf '%s' "$d"
}
real_mktemp="$(command -v mktemp)"
leftovers() { find "$1" -maxdepth 1 -name '.status.json.*' | wc -l | tr -d ' '; }

# 19. A failing write_status (chmod fails after its mktemp) leaves no
#     .status.json.* temp file behind, however often it is retried.
d19="$(mktemp -d)"
s19="$(stub_dir "$(mktemp -d)")"
printf '#!%s\nexit 1\n' "$BASH" > "${s19}/bin/chmod"
chmod +x "${s19}/bin/chmod"
rc=0
PATH="${s19}/bin:${PATH}" bash "$SCRIPT" --state-dir "$d19" --host "test-host" --ha-version "2025.10.0" \
  --input-file "${FIXTURES}/alerts-valid.json" 2> /dev/null || rc=$?
assert_eq "2" "$rc" "failing write exit code"
assert_eq "0" "$(leftovers "$d19")" "failing write leaves no status temp file"

# 20. A failure inside a command substitution (mktemp for the result file) is
#     handled once, by the main shell: the subshell does not write status.json
#     itself, and nothing leaks even when the status write fails too.
s20="$(stub_dir "$(mktemp -d)")"
# shellcheck disable=SC2016 # the stub body is literal; only %s are filled in
printf '#!%s\nprintf "%%s\\n" "$*" >> "%s/calls"\nfor a in "$@"; do [[ "$a" == *advisory-check-result* ]] && exit 1; done\nexec %s "$@"\n' \
  "$BASH" "$s20" "$real_mktemp" > "${s20}/bin/mktemp"
chmod +x "${s20}/bin/mktemp"
d20="$(mktemp -d)"
rc=0
PATH="${s20}/bin:${PATH}" bash "$SCRIPT" --state-dir "$d20" --host "test-host" --ha-version "2025.10.0" \
  --input-file "${FIXTURES}/alerts-valid.json" 2> /dev/null || rc=$?
assert_eq "2" "$rc" "substitution failure exit code"
assert_eq "false" "$(jq -r '.fetch_ok' "${d20}/status.json")" "substitution failure fetch_ok"
assert_eq "1" "$(grep -c 'status.json' "${s20}/calls")" "substitution failure writes status once"
# ... and with the status write failing as well.
printf '#!%s\nexit 1\n' "$BASH" > "${s20}/bin/chmod"
chmod +x "${s20}/bin/chmod"
d20b="$(mktemp -d)"
rc=0
PATH="${s20}/bin:${PATH}" bash "$SCRIPT" --state-dir "$d20b" --host "test-host" --ha-version "2025.10.0" \
  --input-file "${FIXTURES}/alerts-valid.json" 2> /dev/null || rc=$?
assert_eq "2" "$rc" "substitution and write failure exit code"
assert_eq "0" "$(leftovers "$d20b")" "substitution and write failure leave no status temp file"

# 21. A failure after the final status.json is written (touching a stamp fails)
#     exits 2 but keeps that status: on_error never replaces a completed status
#     and never touches the stamps.
d21="$(mktemp -d)"
ln -s /nonexistent/advisory-ok "${d21}/advisory-ok" # touch fails
rc="$(run_case "$d21" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-valid.json" 2> /dev/null)"
assert_eq "2" "$rc" "stamp failure exit code"
assert_eq "true" "$(jq -r '.fetch_ok' "${d21}/status.json")" "stamp failure keeps fetch_ok"
assert_eq "1" "$(jq '.findings | length' "${d21}/status.json")" "stamp failure keeps findings"
[[ ! -e "${d21}/advisory-clean" ]] || fail "stamp failure must not create advisory-clean"

# 22. Acknowledged findings: --ack-file FILE --ack-sha256 HEX. The file is
#     {"nonce": "<hex>", "acks": [{id, package, reason, tracking_pr, created,
#     expires}, ...]}. advisory-clean is touched iff there are no findings or
#     every finding is covered by an unexpired ack; acks change neither
#     advisory-ok nor the exit code (findings still exit 10), and status.json
#     keeps every finding. All ids, packages and nonces here are made up.
# Dates are relative to today (UTC), so no clock override is needed.
day() { jq -nr --argjson n "$1" '(now + $n * 86400) | strftime("%Y-%m-%d")'; }
sha256_of() { local h; h="$(sha256sum < "$1")"; printf '%s' "${h%% *}"; }
nonce="0123456789abcdef0123456789abcdef"
# ack ID PACKAGE CREATED_OFFSET EXPIRES_OFFSET (offsets in days from today)
ack() {
  jq -nc --arg id "$1" --arg p "$2" --arg c "$(day "$3")" --arg e "$(day "$4")" \
    '{id: $id, package: $p, reason: "made-up reason", tracking_pr: "https://github.com/example/example/pull/1", created: $c, expires: $e}'
}
# alert ID INTEGRATIONS_JSON: an alert affecting 2025.10.0.
alert() {
  jq -nc --arg id "$1" --argjson integ "$2" \
    '{id: $id, title: "t", alert_url: "https://alerts.home-assistant.io/alerts/\($id)/", integrations: $integ,
      homeassistant: {package: "homeassistant", min: "2024.1.0", resolved_in_version: "2099.1.0"}}'
}
core_a="$(alert test-advisory-a '[{"package":"homeassistant"}]')"
pkg_b="$(alert test-advisory-b '[{"package":"example-pkg"}]')"
bare_c="$(alert test-advisory-c '[]')"
# ack_raw DIR FEED_JSON FILE_CONTENT [ARGS...]: the ack file is written verbatim and
# its sha256 passed as --ack-sha256; prints the exit code, stderr to DIR/stderr.
ack_raw() {
  local d="$1" feed="$2" content="$3"
  shift 3
  printf '%s\n' "$feed" > "${d}/feed.json"
  printf '%s\n' "$content" > "${d}/acks.json"
  run_case "$d" --ha-version "2025.10.0" --input-file "${d}/feed.json" \
    --ack-file "${d}/acks.json" --ack-sha256 "$(sha256_of "${d}/acks.json")" "$@" 2> "${d}/stderr"
}
# ack_case DIR FEED_JSON ACKS_JSON [ARGS...]: a well-formed file with the test nonce.
ack_case() {
  local d="$1" feed="$2" acks="$3"
  shift 3
  ack_raw "$d" "$feed" "$(jq -nc --arg n "$nonce" --argjson a "$acks" '{nonce: $n, acks: $a}')" "$@"
}
acked() { jq -c '[.findings[] | .acknowledged]' "$1/status.json"; }
# The run logs the sha256 of the bytes it read, and no content of the file.
logs_hash_only() {
  local d="$1" label="$2"
  grep -qxF "advisory-check: ack file sha256 $(sha256_of "${d}/acks.json")" "${d}/stderr" \
    || fail "${label}: no sha256 log line: $(cat "${d}/stderr")"
  if grep -qE "${nonce}|test-advisory|example-pkg|example-other|made-up reason" "${d}/stderr"; then
    fail "${label}: ack file content in the log: $(cat "${d}/stderr")"
  fi
}

# 22a. Every finding acked: exit 10 still, both stamps, every finding kept and
#      marked acknowledged, with the packages it was matched on.
d22a="$(mktemp -d)"
rc="$(ack_case "$d22a" "[${core_a}]" "[$(ack test-advisory-a homeassistant -1 13)]")"
assert_eq "10" "$rc" "all acked exit code"
assert_eq "true" "$(jq -r '.fetch_ok' "${d22a}/status.json")" "all acked fetch_ok"
assert_eq "[true]" "$(acked "$d22a")" "all acked acknowledged"
assert_eq '["homeassistant"]' "$(jq -c '.findings[0].packages' "${d22a}/status.json")" "all acked packages"
[[ -f "${d22a}/advisory-ok" ]] || fail "all acked should touch advisory-ok"
[[ -f "${d22a}/advisory-clean" ]] || fail "all acked should touch advisory-clean"
logs_hash_only "$d22a" "all acked"
# An alert naming no integration is matched as "homeassistant" (core).
d22a2="$(mktemp -d)"
rc="$(ack_case "$d22a2" "[${bare_c}]" "[$(ack test-advisory-c homeassistant 0 14)]")"
assert_eq "10" "$rc" "bare alert acked exit code"
assert_eq "[true]" "$(acked "$d22a2")" "bare alert acknowledged"
[[ -f "${d22a2}/advisory-clean" ]] || fail "bare alert acked should touch advisory-clean"

# 22b. A new finding beside an acked one removes advisory-clean.
d22b="$(mktemp -d)"
touch "${d22b}/advisory-clean"
rc="$(ack_case "$d22b" "[${core_a},${pkg_b}]" "[$(ack test-advisory-a homeassistant -1 13)]" --components "example-pkg")"
assert_eq "10" "$rc" "new beside acked exit code"
assert_eq "2" "$(jq '.findings | length' "${d22b}/status.json")" "new beside acked finding count"
assert_eq "[true,false]" "$(acked "$d22b")" "new beside acked acknowledged"
[[ -f "${d22b}/advisory-ok" ]] || fail "new beside acked should touch advisory-ok"
[[ ! -e "${d22b}/advisory-clean" ]] || fail "new beside acked must remove advisory-clean"

# 22c. An expired ack no longer covers its finding: clean is removed, the finding
#      counts again. An ack covers through its expires day (UTC), not after it.
d22c="$(mktemp -d)"
touch "${d22c}/advisory-clean"
rc="$(ack_case "$d22c" "[${core_a}]" "[$(ack test-advisory-a homeassistant -20 -6)]")"
assert_eq "10" "$rc" "expired ack exit code"
assert_eq "[false]" "$(acked "$d22c")" "expired ack acknowledged"
[[ -f "${d22c}/advisory-ok" ]] || fail "expired ack should touch advisory-ok"
[[ ! -e "${d22c}/advisory-clean" ]] || fail "expired ack must remove advisory-clean"
d22c2="$(mktemp -d)"
rc="$(ack_case "$d22c2" "[${core_a}]" "[$(ack test-advisory-a homeassistant -15 -1)]")"
assert_eq "10" "$rc" "ack expired yesterday exit code"
assert_eq "[false]" "$(acked "$d22c2")" "ack expired yesterday acknowledged"
[[ ! -e "${d22c2}/advisory-clean" ]] || fail "ack expired yesterday must not touch advisory-clean"
d22c3="$(mktemp -d)"
rc="$(ack_case "$d22c3" "[${core_a}]" "[$(ack test-advisory-a homeassistant -14 0)]")"
assert_eq "[true]" "$(acked "$d22c3")" "ack expiring today acknowledged"
[[ -f "${d22c3}/advisory-clean" ]] || fail "ack expiring today should touch advisory-clean"

# 22d. A finding with several packages on this host is covered only when each of
#      them has an ack (exact id + package; one ack never covers another package).
multi="$(alert test-advisory-m '[{"package":"example-pkg"},{"package":"example-other"}]')"
d22d="$(mktemp -d)"
rc="$(ack_case "$d22d" "[${multi}]" "[$(ack test-advisory-m example-pkg -1 13)]" --components "example-pkg,example-other")"
assert_eq "10" "$rc" "multi-package partly acked exit code"
assert_eq '["example-pkg","example-other"]' "$(jq -c '.findings[0].packages' "${d22d}/status.json")" "multi-package packages"
assert_eq "[false]" "$(acked "$d22d")" "multi-package partly acked"
[[ ! -e "${d22d}/advisory-clean" ]] || fail "multi-package partly acked must not touch advisory-clean"
d22d2="$(mktemp -d)"
rc="$(ack_case "$d22d2" "[${multi}]" "[$(ack test-advisory-m example-pkg -1 13),$(ack test-advisory-m example-other -1 13)]" --components "example-pkg,example-other")"
assert_eq "[true]" "$(acked "$d22d2")" "multi-package fully acked"
[[ -f "${d22d2}/advisory-clean" ]] || fail "multi-package fully acked should touch advisory-clean"

# 22e. An ack file with no entries: exit 0 and both stamps with no findings; a
#      finding is unacknowledged.
d22e="$(mktemp -d)"
rc="$(ack_case "$d22e" "[${core_a}]" "[]" --ha-version "2099.1.0")"
assert_eq "0" "$rc" "empty ack file clean exit code"
[[ -f "${d22e}/advisory-clean" ]] || fail "empty ack file clean should touch advisory-clean"
d22e2="$(mktemp -d)"
rc="$(ack_case "$d22e2" "[${core_a}]" "[]")"
assert_eq "10" "$rc" "empty ack file finding exit code"
assert_eq "[false]" "$(acked "$d22e2")" "empty ack file finding acknowledged"
# Without --ack-file (the default) findings are unacknowledged, as before.
d22e3="$(mktemp -d)"
printf '[%s]\n' "$core_a" > "${d22e3}/feed.json"
rc="$(run_case "$d22e3" --ha-version "2025.10.0" --input-file "${d22e3}/feed.json")"
assert_eq "10" "$rc" "no ack file exit code"
assert_eq "[false]" "$(acked "$d22e3")" "no ack file acknowledged"
[[ ! -e "${d22e3}/advisory-clean" ]] || fail "no ack file must not touch advisory-clean"

# 22f. The ack file fails the run closed (exit 2, fetch_ok=false, no fresh stamps)
#      with its own message, and never logs its content.
check_failed() {
  local d="$1" label="$2" want="$3"
  assert_eq "false" "$(jq -r '.fetch_ok' "${d}/status.json")" "${label} fetch_ok"
  [[ ! -e "${d}/advisory-ok" ]] || fail "${label} must not touch advisory-ok"
  [[ ! -e "${d}/advisory-clean" ]] || fail "${label} must not touch advisory-clean"
  grep -qF -- "$want" "${d}/stderr" || fail "${label} message: want '${want}', got: $(cat "${d}/stderr")"
  if grep -qE "${nonce}|test-advisory|example-pkg|example-other|made-up reason" "${d}/stderr"; then
    fail "${label}: ack file content in the log: $(cat "${d}/stderr")"
  fi
}
ack_fails() {
  local label="$1" feed="$2" acks="$3" want="$4" d rc
  shift 4
  d="$(mktemp -d)"
  rc="$(ack_case "$d" "$feed" "$acks" "$@")"
  assert_eq "2" "$rc" "${label} exit code"
  check_failed "$d" "$label" "$want"
}
raw_fails() {
  local label="$1" content="$2" want="$3" d rc
  d="$(mktemp -d)"
  rc="$(ack_raw "$d" "[${core_a}]" "$content")"
  assert_eq "2" "$rc" "${label} exit code"
  check_failed "$d" "$label" "$want"
}
good="$(ack test-advisory-a homeassistant -1 13)"
# An ack that matches no current finding (stale: the list must not rot), expired
# or not, a right id with the wrong package, and an integration not on this host.
ack_fails "unmatched ack" "[${core_a}]" "[${good},$(ack test-advisory-gone homeassistant -1 13)]" "ack file: entry 1 matches no current finding"
ack_fails "unmatched expired ack" "[${core_a}]" "[${good},$(ack test-advisory-gone homeassistant -20 -6)]" "ack file: entry 1 matches no current finding"
ack_fails "wrong package" "[${core_a}]" "[$(ack test-advisory-a example-pkg -1 13)]" "ack file: entry 0 matches no current finding"
ack_fails "integration not on this host" "[${core_a},${pkg_b}]" "[${good},$(ack test-advisory-b example-pkg -1 13)]" "ack file: entry 1 matches no current finding"
ack_fails "ack with no findings" "[${core_a}]" "[${good}]" "ack file: entry 0 matches no current finding" --ha-version "2099.1.0"
# HA disabled on the host: no finding can exist, so any ack is unmatched.
d22g="$(mktemp -d)"
jq -nc --arg n "$nonce" --argjson a "[${good}]" '{nonce: $n, acks: $a}' > "${d22g}/acks.json"
rc="$(run_case "$d22g" --ack-file "${d22g}/acks.json" --ack-sha256 "$(sha256_of "${d22g}/acks.json")" 2> "${d22g}/stderr")"
assert_eq "2" "$rc" "ack with HA disabled exit code"
check_failed "$d22g" "ack with HA disabled" "ack file: entry 0 matches no current finding"
# The file itself: missing, a digest mismatch, half the options, bad JSON, bad shape.
d22h="$(mktemp -d)"
rc="$(run_case "$d22h" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-valid.json" \
  --ack-file "${d22h}/missing.json" --ack-sha256 "$(printf '0%.0s' $(seq 1 64))" 2> "${d22h}/stderr")"
assert_eq "2" "$rc" "missing ack file exit code"
check_failed "$d22h" "missing ack file" "ack file: cannot read"
d22i="$(mktemp -d)"
jq -nc --arg n "$nonce" --argjson a "[${good}]" '{nonce: $n, acks: $a}' > "${d22i}/acks.json"
printf '[%s]\n' "$core_a" > "${d22i}/feed.json"
rc="$(run_case "$d22i" --ha-version "2025.10.0" --input-file "${d22i}/feed.json" \
  --ack-file "${d22i}/acks.json" --ack-sha256 "$(printf 'a%.0s' $(seq 1 64))" 2> "${d22i}/stderr")"
assert_eq "2" "$rc" "sha256 mismatch exit code"
check_failed "$d22i" "sha256 mismatch" "ack file: sha256 does not match"
logs_hash_only "$d22i" "sha256 mismatch"
d22j="$(mktemp -d)"
rc="$(run_case "$d22j" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-valid.json" \
  --ack-file "${d22i}/acks.json" 2> "${d22j}/stderr")"
assert_eq "2" "$rc" "ack file without digest exit code"
check_failed "$d22j" "ack file without digest" "ack file: --ack-file and --ack-sha256 go together"
d22k="$(mktemp -d)"
rc="$(run_case "$d22k" --ha-version "2025.10.0" --input-file "${FIXTURES}/alerts-valid.json" \
  --ack-file "${d22i}/acks.json" --ack-sha256 "NOT-A-DIGEST" 2> "${d22k}/stderr")"
assert_eq "2" "$rc" "malformed digest exit code"
check_failed "$d22k" "malformed digest" "ack file: --ack-sha256 must be 64 lowercase hex characters"
raw_fails "invalid JSON" '{"nonce":' "ack file: not valid JSON"
raw_fails "empty file" '' "ack file: expected a JSON object"
raw_fails "bare list" "[${good}]" "ack file: expected a JSON object"
raw_fails "no nonce" "{\"acks\":[${good}]}" "ack file: top-level fields must be exactly acks, nonce"
raw_fails "unknown top-level field" "{\"nonce\":\"${nonce}\",\"acks\":[${good}],\"extra\":1}" "ack file: top-level fields must be exactly acks, nonce"
raw_fails "short nonce" "{\"nonce\":\"${nonce:1}\",\"acks\":[${good}]}" "ack file: nonce must be"
raw_fails "non-hex nonce" "{\"nonce\":\"${nonce//a/g}\",\"acks\":[${good}]}" "ack file: nonce must be"
raw_fails "acks not a list" "{\"nonce\":\"${nonce}\",\"acks\":${good}}" "ack file: acks must be an array"
# Malformed entries.
f=(--arg c "$(day -1)" --arg e "$(day 13)")
mk() { jq -nc "${f[@]}" "$1"; }
# shellcheck disable=SC2016 # a jq program; $c and $e are jq variables
base_ack='{id: "test-advisory-a", package: "homeassistant", reason: "made-up reason", tracking_pr: "https://github.com/example/example/pull/1", created: $c, expires: $e}'
ack_fails "entry not an object" "[${core_a}]" '["x"]' "ack file: entry 0: must be an object"
ack_fails "missing field" "[${core_a}]" "[$(mk "$base_ack | del(.expires)")]" "ack file: entry 0: fields must be exactly"
ack_fails "unknown field" "[${core_a}]" "[$(mk "$base_ack + {extra: \"x\"}")]" "ack file: entry 0: fields must be exactly"
ack_fails "empty reason" "[${core_a}]" "[$(mk "$base_ack + {reason: \"\"}")]" "ack file: entry 0: reason"
ack_fails "numeric id" "[${core_a}]" "[$(mk "$base_ack + {id: 7}")]" "ack file: entry 0: id"
ack_fails "wildcard id" "[${core_a}]" "[$(mk "$base_ack + {id: \"test-advisory-*\"}")]" "ack file: entry 0: id"
ack_fails "regex id" "[${core_a}]" "[$(mk "$base_ack + {id: \"test-advisory-.*\"}")]" "ack file: entry 0: id"
ack_fails "wildcard package" "[${core_a}]" "[$(mk "$base_ack + {package: \"*\"}")]" "ack file: entry 0: package"
ack_fails "bad tracking_pr" "[${core_a}]" "[$(mk "$base_ack + {tracking_pr: \"soon\"}")]" "ack file: entry 0: tracking_pr"
ack_fails "bad date format" "[${core_a}]" "[$(mk "$base_ack + {expires: \"2026-1-5\"}")]" "ack file: entry 0: expires is not a valid date"
ack_fails "impossible date" "[${core_a}]" "[$(mk "$base_ack + {created: \"2026-02-30\"}")]" "ack file: entry 0: created is not a valid date"
ack_fails "span over 14 days" "[${core_a}]" "[$(ack test-advisory-a homeassistant -1 14)]" "ack file: entry 0: expires must be at most 14 days after created"
ack_fails "expires before created" "[${core_a}]" "[$(ack test-advisory-a homeassistant 0 -1)]" "ack file: entry 0: expires must be after created"
ack_fails "created in the future" "[${core_a}]" "[$(ack test-advisory-a homeassistant 1 5)]" "ack file: entry 0: created is in the future"
ack_fails "duplicate entry" "[${core_a}]" "[${good},${good}]" "ack file: entries 0 and 1 are duplicates"

printf 'PASS: all advisory-check tests passed\n'
