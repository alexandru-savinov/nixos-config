#!/usr/bin/env bash
#
# Diagnostic for n8n workflow deployment issues: compares a source workflow
# (JSON on stdin) with the copy in n8n's database.
#
# Installed by modules/services/n8n.nix as n8n-diagnose-workflow. It reads n8n's
# private state directory, so it runs only as the n8n user, never as root, and
# takes the source workflow JSON on stdin (the caller's checkout need not be
# readable by n8n):
#
#   sudo -u n8n n8n-diagnose-workflow <workflow-name> < n8n-workflows/<workflow-name>.json
#
# It only reads: the database is opened with sqlite3 -readonly (no rc file), the n8n CLI is not
# used, and it makes no network request. Everything printed from the JSON or the
# database has control characters removed first.

set -euo pipefail

WORKFLOW_NAME="${1:-}"
if [[ ! "$WORKFLOW_NAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "Usage: sudo -u n8n n8n-diagnose-workflow <workflow-name> < n8n-workflows/<workflow-name>.json" >&2
  exit 1
fi
RUN_AS="sudo -u n8n n8n-diagnose-workflow $WORKFLOW_NAME < n8n-workflows/$WORKFLOW_NAME.json"

# n8n's state directory is 0700 n8n: only the n8n user may read it, and root must not write it.
if [[ "$(id -un)" != n8n ]]; then
  echo "ERROR: run this as the n8n user, never as root:" >&2
  echo "  $RUN_AS" >&2
  exit 1
fi
if [[ -t 0 ]]; then
  echo "ERROR: give the source workflow JSON on stdin:" >&2
  echo "  $RUN_AS" >&2
  exit 1
fi

for cmd in jq sqlite3 sha256sum tr; do
  if ! command -v "$cmd" &> /dev/null; then
    echo "ERROR: Required command '$cmd' not found" >&2
    exit 1
  fi
done

# Untrusted text (from the JSON or the database) is printed only through clean():
# control characters other than newline, escape sequences included, are removed.
clean() { LC_ALL=C tr -d '\000-\011\013-\037\177'; }
say() { printf '%s\n' "$*" | clean; }

DB_PATH="/var/lib/n8n/.n8n/database.sqlite"
SOURCE_NAME="n8n-workflows/${WORKFLOW_NAME}.json"
SOURCE_FILE=$(mktemp)
DB_FILE=$(mktemp)
PUB_FILE=$(mktemp)
trap 'rm -f "$SOURCE_FILE" "$DB_FILE" "$PUB_FILE" "$PUB_FILE.rows"' EXIT
cat > "$SOURCE_FILE"

echo "=== n8n Workflow Diagnostic Tool ==="
echo "Workflow: $WORKFLOW_NAME"
echo

if [[ ! -s "$SOURCE_FILE" ]]; then
  echo "ERROR: Source JSON on stdin is empty" >&2
  exit 1
fi
if ! jq -e 'type == "object"' "$SOURCE_FILE" > /dev/null 2>&1; then
  echo "ERROR: Source JSON on stdin is not a JSON object" >&2
  exit 1
fi
if [[ ! -f "$DB_PATH" ]]; then
  echo "ERROR: n8n database not found: $DB_PATH" >&2
  exit 1
fi

# The id goes into SQL. It is checked inside jq, on the original string, so a trailing
# newline (which a shell substitution would strip) cannot slip through.
WORKFLOW_ID=$(jq -r 'if (.id | type) == "string" and (.id | test("\\A[A-Za-z0-9_-]+\\z")) then .id else "" end' "$SOURCE_FILE")
if [[ -z "$WORKFLOW_ID" ]]; then
  echo "ERROR: Invalid or missing workflow id in the source JSON" >&2
  exit 1
fi

# Values from the JSON or the database are printed as JSON strings (@json): quotes around
# them, and newlines, carriage returns and other control characters visibly escaped.
echo "[1] Source"
echo "  File: $SOURCE_NAME (stdin)"
echo "  Workflow ID: $WORKFLOW_ID"
echo "  Nodes: $(jq '.nodes | length' "$SOURCE_FILE")"
echo "  Connections: $(jq '.connections | length' "$SOURCE_FILE")"
echo

q() { sqlite3 -readonly -batch -init /dev/null "$@"; }
echo "[2] Database"
DB_EXISTS=$(q "$DB_PATH" "SELECT COUNT(*) FROM workflow_entity WHERE id='$WORKFLOW_ID';")
if [[ "$DB_EXISTS" == "0" ]]; then
  echo "  Workflow NOT found in database"
  echo "  Action: import $SOURCE_NAME as n8n (n8n import:workflow)"
  exit 0
fi
echo "  Workflow found in database"
# The draft: the editable workflow_entity row (name, nodes, connections, settings).
q -json "$DB_PATH" \
  "SELECT name, nodes, connections, settings, activeVersionId FROM workflow_entity WHERE id='$WORKFLOW_ID';" \
  | jq '.[0] | {name, nodes: (.nodes | fromjson? // .), connections: (.connections | fromjson? // .), settings: ((.settings // "{}") | fromjson? // .), activeVersionId}' \
    > "$DB_FILE"
# The published version, which n8n runs: the workflow_history row named by
# workflow_entity.activeVersionId, with the workflow's settings.
ACTIVE_VERSION=$(jq -r 'if (.activeVersionId | type) == "string" and (.activeVersionId | test("\\A[A-Za-z0-9_-]+\\z")) then .activeVersionId else "" end' "$DB_FILE")
PUBLISHED=no
if [[ -n "$ACTIVE_VERSION" ]]; then
  q -json "$DB_PATH" \
    "SELECT nodes, connections FROM workflow_history WHERE versionId='$ACTIVE_VERSION' AND workflowId='$WORKFLOW_ID';" \
    > "$PUB_FILE.rows"
  if [[ "$(jq 'length' "$PUB_FILE.rows" 2> /dev/null || echo 0)" == "1" ]]; then
    jq --slurpfile d "$DB_FILE" '.[0] | {name: $d[0].name, nodes: (.nodes | fromjson? // .), connections: (.connections | fromjson? // .), settings: $d[0].settings}' \
      "$PUB_FILE.rows" > "$PUB_FILE"
    PUBLISHED=yes
    echo "  Published version (what n8n runs): $ACTIVE_VERSION"
  else
    echo "  Published version $ACTIVE_VERSION not found in workflow_history"
  fi
else
  echo "  Not active: no published version (n8n runs nothing for it)"
fi
echo

echo "[3] Node counts"
echo "  Source: $(jq '.nodes | length' "$SOURCE_FILE") nodes"
echo "  Draft: $(jq '.nodes | length' "$DB_FILE") nodes"
[[ "$PUBLISHED" == no ]] || echo "  Published: $(jq '.nodes | length' "$PUB_FILE") nodes"
echo

echo "[4] Nodes (names and types as JSON strings)"
echo "  Source nodes:"
jq -r '.nodes[] | "    - \(.name | tostring | @json) (\(.type | tostring | @json))"' "$SOURCE_FILE" | clean
echo "  Draft nodes:"
jq -r '.nodes[] | "    - \(.name | tostring | @json) (\(.type | tostring | @json))"' "$DB_FILE" | clean
if [[ "$PUBLISHED" == yes ]]; then
  echo "  Published nodes:"
  jq -r '.nodes[] | "    - \(.name | tostring | @json) (\(.type | tostring | @json))"' "$PUB_FILE" | clean
fi
echo

echo "[5] Duplicate names"
DUPLICATE_COUNT=$(q "$DB_PATH" "SELECT COUNT(*) FROM workflow_entity WHERE name=(SELECT name FROM workflow_entity WHERE id='$WORKFLOW_ID');")
if [[ "$DUPLICATE_COUNT" =~ ^[0-9]+$ ]] && [[ "$DUPLICATE_COUNT" -gt 1 ]]; then
  echo "  Found $DUPLICATE_COUNT workflows with the same name:"
  q -json "$DB_PATH" "SELECT id, active, updatedAt FROM workflow_entity WHERE name=(SELECT name FROM workflow_entity WHERE id='$WORKFLOW_ID');" \
    | jq -r '.[] | "    \(.id | tostring | @json) active=\(.active | tostring | @json) updated=\(.updatedAt | tostring | @json)"' | clean
else
  echo "  No duplicates found"
fi
echo

echo "[6] Webhook registration (database only; no request is made)"
WEBHOOK_PATH=$(jq -r '[.nodes[] | select(.type=="n8n-nodes-base.webhook") | .parameters.path // empty][0] // empty | tostring | select(test("\\A[a-zA-Z0-9/_-]+\\z"))' "$SOURCE_FILE")
WEBHOOK_METHOD=$(jq -r '[.nodes[] | select(.type=="n8n-nodes-base.webhook") | .parameters.httpMethod // "GET"][0] // "GET" | tostring | select(test("\\A[A-Z]+\\z"))' "$SOURCE_FILE")
if ! jq -e '[.nodes[] | select(.type=="n8n-nodes-base.webhook")] | length > 0' "$SOURCE_FILE" > /dev/null; then
  echo "  No webhook nodes found"
elif [[ -z "$WEBHOOK_PATH" || -z "$WEBHOOK_METHOD" ]]; then
  echo "  Webhook path or method contains unexpected characters; skipped"
else
  echo "  Expected webhook: $WEBHOOK_METHOD $WEBHOOK_PATH"
  WEBHOOK_COUNT=$(q "$DB_PATH" "SELECT COUNT(*) FROM webhook_entity WHERE webhookPath='$WEBHOOK_PATH' AND method='$WEBHOOK_METHOD' AND workflowId='$WORKFLOW_ID';")
  echo "  Registered in database for this workflow and method: $WEBHOOK_COUNT"
fi
echo

echo "[7] Content comparison: name, nodes, connections and settings"
hash() { jq -S '{name, nodes, connections, settings: (.settings // {})}' "$1" | sha256sum | cut -d' ' -f1; }
differs() {
  local k
  for k in name nodes connections settings; do
    if [[ "$(jq -S ".$k // null" "$SOURCE_FILE")" != "$(jq -S ".$k // null" "$1")" ]]; then
      echo "    differs: $k"
    fi
  done
}
SOURCE_HASH=$(hash "$SOURCE_FILE")
DRAFT_HASH=$(hash "$DB_FILE")
echo "  Source hash: $SOURCE_HASH"
echo "  Draft hash: $DRAFT_HASH"
if [[ "$SOURCE_HASH" == "$DRAFT_HASH" ]]; then echo "  Draft: same as the source"; else echo "  Draft: DIFFERENT from the source"; differs "$DB_FILE"; fi
if [[ "$PUBLISHED" == yes ]]; then
  PUB_HASH=$(hash "$PUB_FILE")
  echo "  Published hash: $PUB_HASH"
  if [[ "$SOURCE_HASH" == "$PUB_HASH" ]]; then
    echo "  IDENTICAL: the published version n8n runs matches the source (name, nodes, connections, settings)"
  else
    echo "  PUBLISHED VERSION IS DIFFERENT: n8n runs a version that does not match the source"
    differs "$PUB_FILE"
  fi
else
  echo "  No published version to compare: n8n is not running this workflow"
fi
if [[ "$PUBLISHED" != yes || "$SOURCE_HASH" != "$PUB_HASH" ]]; then
  echo
  echo "Recommended fix (as n8n, never as root):"
  echo "  1. Delete and re-import the workflow from $SOURCE_NAME with the n8n CLI, as n8n"
  echo "  2. Activate (publish) it, then restart n8n: sudo systemctl restart n8n"
  echo "  3. Verify: $RUN_AS"
fi
echo
echo "=== Diagnostic Complete ==="
