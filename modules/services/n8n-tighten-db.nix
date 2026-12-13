# Tightens n8n's database files (database.sqlite and its sidecars) to 0600. Run
# as n8n by the root setup, with n8n's data directory as $1. `find` and `chmod`
# are build-time arguments so a test can inject a chmod that removes a sidecar
# first (the race with another writer); nothing is read from the environment.
{ pkgs
, find ? "${pkgs.findutils}/bin/find"
, chmod ? "${pkgs.coreutils}/bin/chmod"
}:
pkgs.writeShellScript "n8n-tighten-db" ''
  set -euo pipefail
  dir=$1
  # Best effort: a sidecar (-journal, -wal, -shm) can vanish between the listing
  # and chmod while another writer finishes a transaction; that is not an error.
  ${find} -P "$dir" -ignore_readdir_race -xdev -mindepth 1 -maxdepth 1 -name 'database.sqlite*' -type f -exec ${chmod} 0600 {} + 2>/dev/null || true
  # What must hold: no database file that still exists is open to others. The check
  # itself must succeed (a vanished entry is ignored, any other error stops).
  if ! open=$(${find} -P "$dir" -ignore_readdir_race -xdev -mindepth 1 -maxdepth 1 -name 'database.sqlite*' -type f -perm /0077 -print -quit); then
    echo "ERROR: cannot check the n8n database file modes in $dir" >&2
    exit 1
  fi
  if [[ -n "$open" ]]; then
    echo "ERROR: an n8n database file is still readable by others: $open" >&2
    exit 1
  fi
''
