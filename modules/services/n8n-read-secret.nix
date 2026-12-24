# A secret's value as systemd's EnvironmentFile parser sees it: one line, surrounding
# blanks removed. n8n's setup (for the service's env) and workflow sync (for the CLI)
# both read secrets only through this, so the two always get the same key. It fails
# (non-zero, nothing printed) on a missing, unreadable, empty or blank-only file.
{ pkgs }:
pkgs.writeShellScript "n8n-read-secret" ''
  set -euo pipefail
  # A file that cannot be read, or holds no value, is an error with no output.
  value=$(${pkgs.coreutils}/bin/tr -d '\r\n' < "$1" | ${pkgs.gnused}/bin/sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  if [[ -z "$value" ]]; then
    echo "ERROR: no value in $1" >&2
    exit 1
  fi
  printf '%s' "$value"
''
