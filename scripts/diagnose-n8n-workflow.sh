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
trap 'rm -f "$SOURCE_FILE" "$DB_FILE"' EXIT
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

# The id goes into SQL: it must be a plain string of safe characters.
WORKFLOW_ID=$(jq -r 'if (.id | type) == "string" then .id else "" end' "$SOURCE_FILE")
if [[ ! "$WORKFLOW_ID" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "ERROR: Invalid or missing workflow id in the source JSON" >&2
  exit 1
fi

echo "[1] Source"
echo "  File: $SOURCE_NAME (stdin)"
echo "  Workflow ID: $WORKFLOW_ID"
echo "  Nodes: $(jq '.nodes | length' "$SOURCE_FILE")"
echo "  Connections: $(jq '.connections | length' "$SOURCE_FILE")"
echo

echo "[2] Database"
DB_EXISTS=$(sqlite3 -readonly -batch -init /dev/null "$DB_PATH" "SELECT COUNT(*) FROM workflow_entity WHERE id='$WORKFLOW_ID';")
if [[ "$DB_EXISTS" == "0" ]]; then
  echo "  Workflow NOT found in database"
  echo "  Action: import $SOURCE_NAME as n8n (n8n import:workflow)"
  exit 0
fi
echo "  Workflow found in database"
# The stored workflow, read-only: name, nodes, connections and settings are JSON text columns.
sqlite3 -readonly -batch -init /dev/null -json "$DB_PATH" \
  "SELECT name, nodes, connections, settings FROM workflow_entity WHERE id='$WORKFLOW_ID';" \
  | jq '.[0] | {name, nodes: (.nodes | fromjson? // .), connections: (.connections | fromjson? // .), settings: ((.settings // "{}") | fromjson? // .)}' \
    > "$DB_FILE"
echo

echo "[3] Node counts"
SOURCE_NODE_COUNT=$(jq '.nodes | length' "$SOURCE_FILE")
DB_NODE_COUNT=$(jq '.nodes | length' "$DB_FILE")
echo "  Source: $SOURCE_NODE_COUNT nodes"
echo "  Database: $DB_NODE_COUNT nodes"
if [[ "$SOURCE_NODE_COUNT" != "$DB_NODE_COUNT" ]]; then
  echo "  NODE COUNT MISMATCH"
else
  echo "  Node counts match"
fi
echo

echo "[4] Nodes"
echo "  Source nodes:"
jq -r '.nodes[] | "    - \(.name) (\(.type))"' "$SOURCE_FILE" | clean
echo "  Database nodes:"
jq -r '.nodes[] | "    - \(.name) (\(.type))"' "$DB_FILE" | clean
echo

echo "[5] Duplicate names"
DUPLICATE_COUNT=$(sqlite3 -readonly -batch -init /dev/null "$DB_PATH" "SELECT COUNT(*) FROM workflow_entity WHERE name=(SELECT name FROM workflow_entity WHERE id='$WORKFLOW_ID');")
if [[ "$DUPLICATE_COUNT" -gt 1 ]]; then
  echo "  Found $DUPLICATE_COUNT workflows with the same name:"
  sqlite3 -readonly -batch -init /dev/null "$DB_PATH" "SELECT id, active, updatedAt FROM workflow_entity WHERE name=(SELECT name FROM workflow_entity WHERE id='$WORKFLOW_ID');" | clean | sed 's/^/    /'
else
  echo "  No duplicates found"
fi
echo

echo "[6] Webhook registration (database only; no request is made)"
WEBHOOK_PATH=$(jq -r '[.nodes[] | select(.type=="n8n-nodes-base.webhook") | .parameters.path // empty][0] // empty' "$SOURCE_FILE")
if [[ -z "$WEBHOOK_PATH" ]]; then
  echo "  No webhook nodes found"
elif [[ ! "$WEBHOOK_PATH" =~ ^[a-zA-Z0-9/_-]+$ ]]; then
  echo "  Webhook path contains unexpected characters; skipped"
else
  say "  Expected webhook path: $WEBHOOK_PATH"
  WEBHOOK_COUNT=$(sqlite3 -readonly -batch -init /dev/null "$DB_PATH" "SELECT COUNT(*) FROM webhook_entity WHERE webhookPath='$WEBHOOK_PATH';")
  echo "  Registered in database: $WEBHOOK_COUNT"
  if [[ "$WEBHOOK_COUNT" -gt 1 ]]; then
    echo "  Multiple webhooks registered for the same path"
  fi
fi
echo

echo "[7] Content comparison: name, nodes, connections and settings"
hash() { jq -S '{name, nodes, connections, settings: (.settings // {})}' "$1" | sha256sum | cut -d' ' -f1; }
SOURCE_HASH=$(hash "$SOURCE_FILE")
DB_HASH=$(hash "$DB_FILE")
echo "  Source hash: $SOURCE_HASH"
echo "  Database hash: $DB_HASH"
if [[ "$SOURCE_HASH" != "$DB_HASH" ]]; then
  echo "  WORKFLOWS ARE DIFFERENT (name, nodes, connections or settings)"
  for k in name nodes connections settings; do
    if [[ "$(jq -S ".$k // null" "$SOURCE_FILE")" != "$(jq -S ".$k // null" "$DB_FILE")" ]]; then
      echo "    differs: $k"
    fi
  done
  echo
  echo "Recommended fix (as n8n, never as root):"
  echo "  1. Delete and re-import the workflow from $SOURCE_NAME with the n8n CLI, as n8n"
  echo "  2. Activate it, then restart n8n: sudo systemctl restart n8n"
  echo "  3. Verify: $RUN_AS"
else
  echo "  IDENTICAL in name, nodes, connections and settings"
fi

echo
echo "=== Diagnostic Complete ==="
