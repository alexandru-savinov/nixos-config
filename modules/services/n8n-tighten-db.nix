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
  ${find} -P "$dir" -xdev -mindepth 1 -maxdepth 1 -name 'database.sqlite*' -type f -exec ${chmod} 0600 {} +
''
