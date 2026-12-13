#!/usr/bin/env bash
# Checks installed service versions against published security advisories,
# writes status.json atomically, and maintains vigil stamp files.
set -euo pipefail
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
# shellcheck disable=SC2329 # invoked by the EXIT trap below
cleanup() {
  if [[ -n "$tmp_feed" ]]; then rm -f -- "$tmp_feed"; fi
  if [[ -n "$tmp_status" ]]; then rm -f -- "$tmp_status"; fi
}
trap cleanup EXIT

write_status() {
  local fetch_ok="$1"
  local findings_json="$2"
  local unranged_json="${3:-[]}"
  local checked_at
  checked_at="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

  tmp_status="$(mktemp "${state_dir}/.status.json.XXXXXX")"
  jq -n \
    --arg checked_at "$checked_at" \
    --arg host "$host_name" \
    --arg ha_version "$ha_version" \
    --argjson fetch_ok "$fetch_ok" \
    --argjson findings "$findings_json" \
    --argjson unranged "$unranged_json" \
    '{
      checked_at: $checked_at,
      host: $host,
      ha_version: (if $ha_version == "" then null else $ha_version end),
      fetch_ok: $fetch_ok,
      findings: $findings,
      unranged: $unranged
    }' > "$tmp_status"
  chmod 0644 "$tmp_status"
  mv -f -- "$tmp_status" "${state_dir}/status.json"
  tmp_status=""
}

# If Home Assistant is not enabled on this host, record a clean check without
# making unnecessary outbound requests.
if [[ -z "$ha_version" ]]; then
  write_status true "[]"
  touch "${state_dir}/advisory-ok" "${state_dir}/advisory-clean"
  exit 0
fi

feed_file=""
if [[ -n "$input_file" ]]; then
  if [[ ! -r "$input_file" ]]; then
    printf 'advisory-check: input file not readable: %s\n' "$input_file" >&2
    write_status false "[]"
    exit 2
  fi
  feed_file="$input_file"
else
  tmp_feed="$(mktemp "${TMPDIR:-/tmp}/advisory-check-alerts.XXXXXX")"
  if ! curl --fail --silent --show-error --max-time 30 --proto =https --output "$tmp_feed" "$feed_url"; then
    printf 'advisory-check: failed to fetch %s\n' "$feed_url" >&2
    write_status false "[]"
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

# Deliberate: an alert with no version range (homeassistant absent, null, or
# with neither a lower nor an upper bound) is listed under "unranged" in
# status.json, never counted as applying: it is not a finding and changes
# neither the exit code nor the stamps. It cannot be matched against the
# running version, and a finding that no upgrade can clear would keep the
# check red with nothing to act on. An unparseable bound still fails the run
# (parse_ver). Pinned by tests 5, 5b and 5c in tests/advisory-check-test.sh
# (fixture alerts-integration-only.json).
def has_range:
  (.homeassistant | type) == "object"
  and any(.homeassistant | .min, .affected_from_version, .resolved_in_version, .max; non_empty_str);

def ha_range_applies($running):
  if (.homeassistant | type) != "object" then
    false
  else
    .homeassistant as $ha
    # Lower bound: min, else affected_from_version (the live feed sends both, equal).
    | (($ha.min | if non_empty_str then . else null end)
       // ($ha.affected_from_version | if non_empty_str then . else null end)) as $min
    | ($ha.resolved_in_version | if non_empty_str then . else null end) as $resolved
    | ($ha.max | if non_empty_str then . else null end) as $max
    | ($resolved // $max) as $upper
    | if ($min == null and $upper == null) then
        false
      else
        (($min == null) or ($running >= ($min | parse_ver)))
        and
        (($upper == null) or ($running < ($upper | parse_ver)))
      end
  end;

if length != 1 or (.[0] | type) != "array" then
  error("expected a top-level JSON array")
elif any(.[0][]; type != "object") then
  error("expected each alert entry to be a JSON object")
else
  ($ha_version | parse_ver) as $running
  | ($components_csv | split(",") | map(select(length > 0))) as $components
  # An alert concerns this host when it names no integration, names core
  # ("homeassistant"), or names an integration this host declares.
  | def for_this_host:
      ((.integrations // []) | length) == 0
      or any((.integrations // [])[]; .package == "homeassistant" or (.package as $p | $components | index($p)));
  {
    findings: [
      .[0][]
      | select(ha_range_applies($running))
      | select(for_this_host)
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
      .[0][]
      | select(has_range | not)
      | select(for_this_host)
      | {
          source: "home-assistant",
          id: (.id // null),
          title: (.title // null),
          url: (.alert_url // null),
          integrations: [(.integrations // [])[] | objects | .package | strings]
        }
    ]
  }
end
EOF

# Empty output (no result at all) is a failure too, never an implicit "no findings".
if ! result_json="$(jq -s --arg ha_version "$ha_version" --arg components_csv "$components" "$jq_filter" "$feed_file")" \
  || [[ -z "$result_json" ]] \
  || ! findings_json="$(jq -ce '.findings | arrays' <<< "$result_json")" \
  || ! unranged_json="$(jq -ce '.unranged | arrays' <<< "$result_json")"; then
  printf 'advisory-check: failed to evaluate alerts (malformed feed or unparseable version)\n' >&2
  write_status false "[]"
  exit 2
fi

write_status true "$findings_json" "$unranged_json"
touch "${state_dir}/advisory-ok"

finding_count="$(jq 'length' <<< "$findings_json")"
if [[ "$finding_count" -gt 0 ]]; then
  rm -f -- "${state_dir}/advisory-clean"
  exit 1
fi

touch "${state_dir}/advisory-clean"
exit 0
