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
ack_file=""
ack_sha256=""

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
    --ack-file)
      # Optional file of acknowledged findings (services.advisory-check.ackFile,
      # a runtime path); it requires --ack-sha256. See "Acknowledged findings".
      [[ $# -ge 2 ]] || { printf 'advisory-check: missing value for %s\n' "$1" >&2; exit 2; }
      ack_file="$2"
      shift 2
      ;;
    --ack-sha256)
      [[ $# -ge 2 ]] || { printf 'advisory-check: missing value for %s\n' "$1" >&2; exit 2; }
      ack_sha256="$2"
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
tmp_ackraw=""
tmp_acks=""
tmp_unmatched=""
tmp_marked=""
# Set once the run's final status.json is written; after that the error path
# no longer rewrites it.
status_final=""
# shellcheck disable=SC2329 # invoked by the EXIT trap below
cleanup() {
  if [[ -n "$tmp_feed" ]]; then rm -f -- "$tmp_feed"; fi
  if [[ -n "$tmp_status" ]]; then rm -f -- "$tmp_status"; fi
  if [[ -n "$tmp_result" ]]; then rm -f -- "$tmp_result"; fi
  if [[ -n "$tmp_ackraw" ]]; then rm -f -- "$tmp_ackraw"; fi
  if [[ -n "$tmp_acks" ]]; then rm -f -- "$tmp_acks"; fi
  if [[ -n "$tmp_unmatched" ]]; then rm -f -- "$tmp_unmatched"; fi
  if [[ -n "$tmp_marked" ]]; then rm -f -- "$tmp_marked"; fi
}
trap cleanup EXIT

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
# shellcheck disable=SC2329 # invoked by the ERR trap below
on_error() {
  trap - ERR
  set +e
  if [[ "$BASHPID" != "$$" ]]; then
    exit 2
  fi
  if [[ -z "$status_final" ]]; then
    write_status false 2> /dev/null
  fi
  exit 2
}
trap on_error ERR

# Acknowledged findings (optional). The ack file is
#   {"nonce": "<32-256 lowercase hex>",
#    "acks": [{"id", "package", "reason", "tracking_pr", "created", "expires"}, ...]}
# A finding is covered by an ack with the same advisory id and package (exact,
# no wildcards) whose `expires` (YYYY-MM-DD, UTC) is today or later.
# advisory-clean is touched iff every finding is covered; acks never change
# advisory-ok, the exit code (findings still exit 10) or which findings
# status.json lists (each carries acknowledged true/false).
# The file is read once into a private temp copy; the sha256 of exactly those
# bytes is logged (the only thing logged about the file: never its nonce or any
# entry) and must equal --ack-sha256. The nonce exists so that the published
# digest cannot be used to confirm guesses about the contents.
# Every failure here is its own error and fails the run (exit 2, fetch_ok=false,
# no stamps), never an empty list: a missing or unreadable file, a digest
# mismatch, a malformed file or entry, `expires` more than 14 days after
# `created`, a `created` in the future, a duplicate entry, and (below) an ack
# that matches no current finding, expired or not, so the list cannot rot.
# Messages name entries by index only.
today="$(date -u +%Y-%m-%d)"
tmp_acks="$(mktemp "${TMPDIR:-/tmp}/advisory-check-acks.XXXXXX")"
tmp_unmatched="$(mktemp "${TMPDIR:-/tmp}/advisory-check-unmatched.XXXXXX")"
# ack_fail MESSAGE: record a failed run for an ack file problem and exit 2.
ack_fail() {
  printf 'advisory-check: ack file: %s\n' "$1" >&2
  write_status false
  exit 2
}
IFS= read -r -d '' acks_filter <<'EOF' || true
def valid_date:
  type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")
  and ((try (strptime("%Y-%m-%d") | mktime | strftime("%Y-%m-%d")) catch null) == .);
def day_number: strptime("%Y-%m-%d") | mktime / 86400 | floor;
# The first problem with entry $e, or null.
def entry_problem($e):
  if ($e | type) != "object" then "must be an object"
  elif ($e | keys) != ["created", "expires", "id", "package", "reason", "tracking_pr"] then
    "fields must be exactly created, expires, id, package, reason, tracking_pr"
  elif ($e.id | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]{0,511}$")) | not then
    "id must be an exact advisory id (letters, digits, '.', '_', '-'; no wildcards)"
  elif ($e.package | type == "string" and test("^[a-z0-9][a-z0-9_-]{0,127}$")) | not then
    "package must be an exact package name (a-z, 0-9, '_', '-'; no wildcards)"
  elif ($e.reason | type == "string" and length > 0 and length <= 512) | not then
    "reason must be a non-empty string of at most 512 characters"
  elif ($e.tracking_pr | type == "string" and test("^https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+$")) | not then
    "tracking_pr must be a GitHub pull request URL"
  elif ($e.created | valid_date | not) then "created is not a valid date (YYYY-MM-DD)"
  elif ($e.expires | valid_date | not) then "expires is not a valid date (YYYY-MM-DD)"
  elif $e.expires <= $e.created then "expires must be after created"
  elif (($e.expires | day_number) - ($e.created | day_number)) > 14 then
    "expires must be at most 14 days after created"
  elif $e.created > $today then "created is in the future"
  else null end;
if length != 1 or (.[0] | type) != "object" then
  { error: "expected a JSON object" }
elif (.[0] | keys) != ["acks", "nonce"] then
  { error: "top-level fields must be exactly acks, nonce" }
elif (.[0].nonce | type == "string" and test("^[0-9a-f]{32,256}$")) | not then
  { error: "nonce must be 32 to 256 lowercase hex characters" }
elif (.[0].acks | type) != "array" then
  { error: "acks must be an array" }
else
  .[0].acks as $acks
  | ([ $acks | to_entries[] | entry_problem(.value) as $m
       | select($m != null) | "entry \(.key): \($m)" ] | first) as $problem
  | if $problem != null then { error: $problem }
    else
      ([ $acks | to_entries | group_by([.value.id, .value.package])[]
         | select(length > 1) | "entries \(.[0].key) and \(.[1].key) are duplicates" ] | first) as $dup
      | if $dup != null then { error: $dup } else { acks: $acks } end
    end
end
EOF
if [[ -z "$ack_file" && -z "$ack_sha256" ]]; then
  printf '[]\n' > "$tmp_acks"
else
  if [[ -z "$ack_file" || -z "$ack_sha256" ]]; then
    ack_fail "--ack-file and --ack-sha256 go together"
  fi
  if [[ ! "$ack_sha256" =~ ^[0-9a-f]{64}$ ]]; then
    ack_fail "--ack-sha256 must be 64 lowercase hex characters"
  fi
  tmp_ackraw="$(mktemp "${TMPDIR:-/tmp}/advisory-check-ackraw.XXXXXX")"
  if ! cat -- "$ack_file" > "$tmp_ackraw" 2> /dev/null; then
    ack_fail "cannot read ${ack_file}"
  fi
  ack_digest="$(sha256sum < "$tmp_ackraw")"
  ack_digest="${ack_digest%% *}"
  printf 'advisory-check: ack file sha256 %s\n' "$ack_digest" >&2
  if [[ "$ack_digest" != "$ack_sha256" ]]; then
    ack_fail "sha256 does not match --ack-sha256 (services.advisory-check.ackSha256)"
  fi
  # jq's own messages could quote the input, so they are dropped.
  if ! jq -s --arg today "$today" "$acks_filter" "$tmp_ackraw" > "$tmp_acks" 2> /dev/null; then
    ack_fail "not valid JSON"
  fi
  ack_error="$(jq -r '.error // empty' "$tmp_acks")"
  if [[ -n "$ack_error" ]]; then
    ack_fail "$ack_error"
  fi
  jq '.acks' "$tmp_acks" > "$tmp_unmatched"
  mv -f -- "$tmp_unmatched" "$tmp_acks"
  tmp_unmatched="$(mktemp "${TMPDIR:-/tmp}/advisory-check-unmatched.XXXXXX")"
fi

# fail_unmatched_acks FILE: FILE holds the index of each ack that matches no
# current finding, one per line. If there is any, name each, record a failed
# run and exit 2.
fail_unmatched_acks() {
  if [[ -s "$1" ]]; then
    while IFS= read -r i; do
      printf 'advisory-check: ack file: entry %s matches no current finding\n' "$i" >&2
    done < "$1"
    write_status false
    exit 2
  fi
}

# If Home Assistant is not enabled on this host, record a clean check without
# making unnecessary outbound requests.
if [[ -z "$ha_version" ]]; then
  # No finding can exist, so every ack is unmatched.
  jq -r 'keys[]' "$tmp_acks" > "$tmp_unmatched"
  fail_unmatched_acks "$tmp_unmatched"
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
      # The packages an ack must name to cover this finding: the alert's
      # integrations on this host, or "homeassistant" (core) when it names none.
      | (if (.packages | length) == 0 then ["homeassistant"]
         else .packages | map(select(. == "homeassistant" or (. as $p | $components | index($p)))) end) as $pk
      | .alert
      | {
          source: "home-assistant",
          id: (.id // null),
          title: (.title // null),
          url: (.alert_url // null),
          fixed_in: (
            (.homeassistant.resolved_in_version | if non_empty_str then . else null end)
            // (.homeassistant.max | if non_empty_str then . else null end)
          ),
          packages: $pk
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

# Mark each finding acknowledged (every package it was matched on has an
# unexpired ack with its id) and list the acks that match no finding at all.
tmp_marked="$(mktemp "${TMPDIR:-/tmp}/advisory-check-marked.XXXXXX")"
if ! jq --slurpfile acks "$tmp_acks" --arg today "$today" '
    $acks[0] as $acks
    | .findings as $fs
    | .findings = [ $fs[] | . as $f
        | . + { acknowledged: (($f.packages | length) > 0
            and all($f.packages[]; . as $p
              | any($acks[]; .id == $f.id and .package == $p and .expires >= $today))) } ]
    | .unmatched_acks = [ $acks | to_entries[] | .value as $a
        | select(any($fs[]; .id == $a.id and any(.packages[]; . == $a.package)) | not)
        | .key ]' "$tmp_result" > "$tmp_marked" \
  || ! mv -f -- "$tmp_marked" "$tmp_result"; then
  printf 'advisory-check: failed to match acknowledged findings\n' >&2
  write_status false
  exit 2
fi
jq -r '.unmatched_acks[]' "$tmp_result" > "$tmp_unmatched"
fail_unmatched_acks "$tmp_unmatched"

finding_count="$(jq '.findings | length' "$tmp_result")"
unacked_count="$(jq '[.findings[] | select(.acknowledged | not)] | length' "$tmp_result")"
if [[ "$unacked_count" -gt 0 ]]; then
  # Remove the clean stamp first: a fresh advisory-ok must never sit beside a
  # stale advisory-clean while status.json holds unacknowledged findings.
  rm -f -- "${state_dir}/advisory-clean"
  write_status true "$tmp_result"
  status_final=1
  touch "${state_dir}/advisory-ok"
  exit 10
fi

# No findings, or every finding acknowledged: both stamps. Findings still exit 10.
write_status true "$tmp_result"
status_final=1
touch "${state_dir}/advisory-ok" "${state_dir}/advisory-clean"
if [[ "$finding_count" -gt 0 ]]; then
  exit 10
fi
exit 0
