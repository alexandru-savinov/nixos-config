#!/usr/bin/env bash
# Checks installed service versions against published security advisories,
# writes status.json atomically, and maintains vigil stamp files.
set -Eeuo pipefail
# Exit codes: 0 clean, 10 findings (the unit's SuccessExitStatus), 2 failure.
# 10 is a code no bash fatal error (1, 2, 126, 127, ...) or coreutils failure
# produces, so nothing but the findings path can read as "findings". Any
# unexpected command failure (full disk, unwritable state directory, ...) goes
# through on_error (below): it records fetch_ok=false if it can, then exits 2.
# -E makes the trap fire inside functions and command substitutions too; in a
# command substitution on_error only exits the subshell, and the main shell,
# which sees the substitution fail, handles the error once.
trap 'exit 2' ERR
umask 022

ha_version=""
state_dir="/var/lib/advisory-check"
feed_url="https://alerts.home-assistant.io/alerts.json"
input_file=""
host_name=""
components=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ha-version)
      [[ $# -ge 2 ]] || { printf 'advisory-check: missing value for %s\n' "$1" >&2; exit 2; }
      ha_version="$2"
      shift 2
      ;;
    --state-dir)
      [[ $# -ge 2 ]] || { printf 'advisory-check: missing value for %s\n' "$1" >&2; exit 2; }
      state_dir="$2"
      shift 2
      ;;
    --feed-url)
      [[ $# -ge 2 ]] || { printf 'advisory-check: missing value for %s\n' "$1" >&2; exit 2; }
      feed_url="$2"
      shift 2
      ;;
    --input-file)
      [[ $# -ge 2 ]] || { printf 'advisory-check: missing value for %s\n' "$1" >&2; exit 2; }
      input_file="$2"
      shift 2
      ;;
    --host)
      [[ $# -ge 2 ]] || { printf 'advisory-check: missing value for %s\n' "$1" >&2; exit 2; }
      host_name="$2"
      shift 2
      ;;
    --components)
      # Comma-separated HA integrations this host declares; an integration alert
      # counts only for these (a core alert, package "homeassistant", always counts).
      [[ $# -ge 2 ]] || { printf 'advisory-check: missing value for %s\n' "$1" >&2; exit 2; }
      components="$2"
      shift 2
      ;;
    *)
      printf 'advisory-check: unknown argument: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "$host_name" ]]; then
  host_name="$(uname -n)"
fi

if [[ ! -d "$state_dir" ]]; then
  printf 'advisory-check: state directory does not exist: %s\n' "$state_dir" >&2
  exit 2
fi

tmp_feed=""
tmp_status=""
tmp_result=""
# Set once the run's final status.json is written; after that the error path
# no longer rewrites it.
status_final=""
# shellcheck disable=SC2329 # invoked by the EXIT trap below
cleanup() {
  if [[ -n "$tmp_feed" ]]; then rm -f -- "$tmp_feed"; fi
  if [[ -n "$tmp_status" ]]; then rm -f -- "$tmp_status"; fi
  if [[ -n "$tmp_result" ]]; then rm -f -- "$tmp_result"; fi
}
trap cleanup EXIT

# Sweep status temp files an earlier run left behind (killed between its mktemp
# and mv). The unit never runs twice at once, so none of them is live.
for stale in "${state_dir}"/.status.json.*; do
  if [[ -f "$stale" ]]; then rm -f -- "$stale"; fi
done

# status.json's fetch_ok means "this result is valid" (the feed was fetched and
# evaluated), not "the run exited 0": a stamp that cannot be touched after the
# final write leaves fetch_ok true and a fresh checked_at while the run exits 2.
# Readers judge the run by the advisory-check unit's result and the age of
# advisory-ok (vigil's advisory-unit and advisory-ok contracts), never by
# status.json alone.
#
# write_status FETCH_OK [RESULT_FILE]: write status.json atomically. Findings
# and unranged alerts come from RESULT_FILE ({findings, unranged}) by file, never
# on a command line (no per-argument size limit); without it both are empty.
# Each step is chained, so a failed write never replaces status.json, and a
# failed write removes its own temp file (as does a retry, for a stale one).
write_status() {
  local fetch_ok="$1"
  local result_file="${2:-}"
  local checked_at
  checked_at="$(date -u +"%Y-%m-%dT%H:%M:%SZ")" || return 1
  local -a result_args=(--argjson r '{"findings": [], "unranged": []}')
  if [[ -n "$result_file" ]]; then
    result_args=(--slurpfile rs "$result_file")
  fi
  if [[ -n "$tmp_status" ]]; then
    rm -f -- "$tmp_status" || true
    tmp_status=""
  fi
  tmp_status="$(mktemp "${state_dir}/.status.json.XXXXXX")" || {
    tmp_status=""
    return 1
  }
  if jq -n \
      --arg checked_at "$checked_at" \
      --arg host "$host_name" \
      --arg ha_version "$ha_version" \
      --argjson fetch_ok "$fetch_ok" \
      "${result_args[@]}" \
      '(if $ARGS.named.rs != null then $ARGS.named.rs[0] else $ARGS.named.r end) as $res
      | {
          checked_at: $checked_at,
          host: $host,
          ha_version: (if $ha_version == "" then null else $ha_version end),
          fetch_ok: $fetch_ok,
          findings: $res.findings,
          unranged: $res.unranged
        }' > "$tmp_status" \
    && chmod 0644 "$tmp_status" \
    && mv -f -- "$tmp_status" "${state_dir}/status.json"; then
    tmp_status=""
    return 0
  fi
  rm -f -- "$tmp_status" || true
  tmp_status=""
  return 1
}

# The ERR handler. In a command substitution's subshell it only exits (2): the
# main shell sees the substitution fail and comes here itself. In the main
# shell it records the failed run (fetch_ok=false, no findings) if the state
# directory still allows it, unless this run's final status.json is already
# written: a later failure (a stamp that cannot be touched, a cleanup error)
# then keeps that status, and the missing or stale stamps carry the failure.
# It never touches the stamps. Either way it exits 2.
# Constraint: use command substitutions only as plain assignments (var="$(...)").
# The subshell test relies on the main shell seeing the substitution fail; in
# `local x="$(...)"`, as a command argument or in <(...) it would not, and the
# error would be lost. ${BASHPID:-$$}: BASHPID is unset before bash 4.
# shellcheck disable=SC2329 # invoked by the ERR trap below
on_error() {
  trap - ERR
  set +e
  if [[ "${BASHPID:-$$}" != "$$" ]]; then
    exit 2
  fi
  if [[ -z "$status_final" ]]; then
    write_status false 2> /dev/null
  fi
  exit 2
}
trap on_error ERR

# If Home Assistant is not enabled on this host, record a clean check without
# making unnecessary outbound requests.
if [[ -z "$ha_version" ]]; then
  write_status true
  status_final=1
  touch "${state_dir}/advisory-ok" "${state_dir}/advisory-clean"
  exit 0
fi

feed_file=""
if [[ -n "$input_file" ]]; then
  if [[ ! -r "$input_file" ]]; then
    printf 'advisory-check: input file not readable: %s\n' "$input_file" >&2
    write_status false
    exit 2
  fi
  feed_file="$input_file"
else
  tmp_feed="$(mktemp "${TMPDIR:-/tmp}/advisory-check-alerts.XXXXXX")"
  # Bounded: at most 5 MB, 30 s per attempt, 3 retries (also on a refused
  # connection) within 90 s, so one network blip does not lose the day's check.
  if ! curl --fail --silent --show-error --proto =https \
    --max-filesize 5M --max-time 30 --retry 3 --retry-connrefused --retry-max-time 90 \
    --output "$tmp_feed" "$feed_url"; then
    printf 'advisory-check: failed to fetch %s\n' "$feed_url" >&2
    write_status false
    exit 2
  fi
  feed_file="$tmp_feed"
fi

IFS= read -r -d '' jq_filter <<'EOF' || true
# A version this parser does not understand (no regex match, or a pre-release
# label other than dev/a/b/rc, e.g. "2024.6.x") is an error, never "no match": the
# error reaches the jq failure path below (fetch_ok=false, exit 2), so an odd
# bound in the feed or an odd running version can never be reported as clean.
def parse_ver:
  . as $v
  | (if type == "string" then
       capture("^(?<maj>[0-9]+)(?:\\.(?<min>[0-9]+))?(?:\\.(?<pat>[0-9]+))?(?:\\.(?<rev>[0-9]+))?(?:\\.?(?<pre>[a-zA-Z]+)(?<prenum>[0-9]*))?$")
     else empty end)
    // error("unparseable version: \($v | tostring)")
  | [
      (.maj | tonumber),
      ((.min // "0") | tonumber),
      ((.pat // "0") | tonumber),
      ((.rev // "0") | tonumber),
      (if .pre == null then 4
       elif .pre == "dev" then 0
       elif .pre == "a" then 1
       elif .pre == "b" then 2
       elif .pre == "rc" then 3
       else error("unparseable version: \($v | tostring)") end),
      (if (.prenum // "") == "" then 0 else (.prenum | tonumber) end)
    ];

def non_empty_str:
  (type == "string") and (length > 0);

# The feed's schema is validated, never guessed at: any shape this script does not
# understand is an error, which takes the failure path below (fetch_ok=false,
# exit 2, no fresh stamps). Every alert is checked, whether or not it concerns
# this host.

# The alert's version range, with every bound parsed up front (no comparison
# can skip one): .homeassistant must be absent/null or an object whose keys are
# only "package" and the four known bounds; each bound must be null or a
# parseable version. An unknown key (a renamed bound such as "fixed_in") and an
# inverted or empty range (lower >= upper) are errors, never "unranged".
# Lower = the lowest of min / affected_from_version, upper = the highest of
# resolved_in_version / max. Widening the interval when the keys disagree is
# deliberate: it can only add false positives (a finding for a version in the
# gap), never miss an affected version, which is the safe direction for an
# alerting tool.
def range_of:
  (.id // "?" | tostring) as $id
  | .homeassistant as $ha
  | if $ha == null then
      { lower: null, upper: null }
    elif ($ha | type) != "object" then
      error("alert \($id): homeassistant range is not an object")
    else
      ($ha | keys - ["package", "min", "affected_from_version", "resolved_in_version", "max"]) as $unknown
      | if $unknown != [] then
          error("alert \($id): unknown homeassistant range key(s): \($unknown | join(", "))")
        else
          [ $ha | to_entries[] | select(.key != "package" and .value != null)
            | { key, v: (.value | parse_ver) } ] as $b
          | { lower: ($b | map(select(.key == "min" or .key == "affected_from_version") | .v) | min),
              upper: ($b | map(select(.key == "resolved_in_version" or .key == "max") | .v) | max) }
          | if .lower != null and .upper != null and .lower >= .upper then
              error("alert \($id): inverted or empty homeassistant range")
            else . end
        end
    end;

# Top-level alert keys are allowlisted (the live feed's keys): a renamed
# "homeassistant" or any new field is a schema change and fails the run.
# id, title and alert_url reach status.json (and the SOC page), so they must be
# strings of at most 512 characters, and alert_url must be on the alerts site.
def check_alert_fields:
  (.id | if type == "string" then . else "?" end) as $id
  | (keys - ["alert_url", "created", "filename", "homeassistant", "id", "integrations", "title"]) as $unknown
  | if $unknown != [] then
      error("alert \($id): unknown alert key(s): \($unknown | join(", "))")
    elif (.id | (type == "string" and length > 0 and length <= 512) | not) then
      error("alert \($id): id must be a non-empty string of at most 512 characters")
    elif (.title | (type == "string" and length > 0 and length <= 512) | not) then
      error("alert \($id): title must be a non-empty string of at most 512 characters")
    elif (.alert_url | (type == "string" and length <= 512 and startswith("https://alerts.home-assistant.io/")) | not) then
      error("alert \($id): alert_url must be a string of at most 512 characters under https://alerts.home-assistant.io/")
    else . end;

# The alert's integration names: .integrations must be absent/null or an array
# of objects, each with a non-empty string "package".
def packages_of:
  (.id // "?" | tostring) as $id
  | if .integrations == null then
      []
    elif (.integrations | type) != "array" then
      error("alert \($id): integrations is not an array")
    else
      .integrations
      | map(if type == "object" and (.package | non_empty_str) then .package
            else error("alert \($id): integration entry without a package name") end)
    end;

# Deliberate: an alert with no version range (homeassistant absent, null, or
# an object with no bound) is listed under "unranged" in status.json, never
# counted as applying: it is not a finding and changes neither the exit code
# nor the stamps. It cannot be matched against the running version, and a
# finding that no upgrade can clear would keep the check red with nothing to
# act on. A malformed range or bound is not "no range": it fails the run.
# Pinned by tests 5, 5b, 5c and 14 in tests/advisory-check-test.sh.
def applies($r; $running):
  ($r.lower != null or $r.upper != null)
  and ($r.lower == null or $running >= $r.lower)
  and ($r.upper == null or $running < $r.upper);

if length != 1 or (.[0] | type) != "array" then
  error("expected a top-level JSON array")
elif (.[0] | length) == 0 then
  # The live feed always holds alerts; an empty one is a broken or subverted
  # response, never "no advisories".
  error("the feed holds no alerts")
elif any(.[0][]; type != "object") then
  error("expected each alert entry to be a JSON object")
else
  ($ha_version | parse_ver) as $running
  | ($components_csv | split(",") | map(select(length > 0))) as $components
  # Validate every alert first; any error stops the run here.
  | [ .[0][] | check_alert_fields | { alert: ., range: range_of, packages: packages_of } ] as $alerts
  # Alerts but no range anywhere means the range moved or was renamed: fail
  # rather than report everything as unranged.
  | if all($alerts[]; .range.lower == null and .range.upper == null) then
      error("no alert carries a homeassistant range")
    else . end
  # An alert concerns this host when it names no integration, names core
  # ("homeassistant"), or names an integration this host declares.
  | def for_this_host:
      (.packages | length) == 0
      or any(.packages[]; . == "homeassistant" or (. as $p | $components | index($p)));
  {
    findings: [
      $alerts[]
      | select(applies(.range; $running))
      | select(for_this_host)
      | .alert
      | {
          source: "home-assistant",
          id: (.id // null),
          title: (.title // null),
          url: (.alert_url // null),
          fixed_in: (
            (.homeassistant.resolved_in_version | if non_empty_str then . else null end)
            // (.homeassistant.max | if non_empty_str then . else null end)
          )
        }
    ],
    unranged: [
      $alerts[]
      | select(.range.lower == null and .range.upper == null)
      | select(for_this_host)
      | .packages as $pk
      | .alert
      | {
          source: "home-assistant",
          id: (.id // null),
          title: (.title // null),
          url: (.alert_url // null),
          integrations: $pk
        }
    ]
  }
end
EOF

# The result goes to a file, never through a shell variable or argument. Empty
# output (no result at all) is a failure too, never an implicit "no findings".
tmp_result="$(mktemp "${TMPDIR:-/tmp}/advisory-check-result.XXXXXX")"
if ! jq -s --arg ha_version "$ha_version" --arg components_csv "$components" "$jq_filter" "$feed_file" > "$tmp_result" \
  || ! jq -e '(.findings | type) == "array" and (.unranged | type) == "array"' "$tmp_result" > /dev/null; then
  printf 'advisory-check: failed to evaluate alerts (malformed feed or unparseable version)\n' >&2
  write_status false
  exit 2
fi

finding_count="$(jq '.findings | length' "$tmp_result")"
if [[ "$finding_count" -gt 0 ]]; then
  # Remove the clean stamp first: a fresh advisory-ok must never sit beside a
  # stale advisory-clean while status.json holds findings.
  rm -f -- "${state_dir}/advisory-clean"
  write_status true "$tmp_result"
  status_final=1
  touch "${state_dir}/advisory-ok"
  exit 10
fi

write_status true "$tmp_result"
status_final=1
touch "${state_dir}/advisory-ok" "${state_dir}/advisory-clean"
exit 0
