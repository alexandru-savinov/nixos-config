# n8n's database tightening: a sidecar that disappears between find's listing and
# chmod (another writer finishing a transaction) is not an error, and a database
# file that still exists and is readable by others is.
{ pkgs }:
let
  realChmod = "${pkgs.coreutils}/bin/chmod";
  # Removes the listed journal before chmod runs: the race, every time.
  vanishChmod = pkgs.writeShellScript "chmod-vanish" ''
    for a in "$@"; do case "$a" in *database.sqlite-journal) ${pkgs.coreutils}/bin/rm -f "$a" ;; esac; done
    exec ${realChmod} "$@"
  '';
  # Changes nothing, so the files keep their modes.
  noopChmod = pkgs.writeShellScript "chmod-noop" "exit 0";
  tighten = chmod: import ../modules/services/n8n-tighten-db.nix { inherit pkgs chmod; };
in
pkgs.runCommand "n8n-tighten-db-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils ];
} ''
  fail=0
  ok() { echo "ok:   $1"; }
  bad() { echo "FAIL: $1"; fail=1; }
  fixture() { # dir: a database and a journal, both 0644
    rm -rf "$1"; mkdir -p "$1"
    printf 'db' > "$1/database.sqlite"; printf 'j' > "$1/database.sqlite-journal"
    chmod 0644 "$1/database.sqlite" "$1/database.sqlite-journal"
  }

  fixture d1
  if ${tighten realChmod} "$PWD/d1" && [ "$(stat -c %a d1/database.sqlite)" = 600 ] && [ "$(stat -c %a d1/database.sqlite-journal)" = 600 ]; then
    ok "every database file ends 0600"
  else bad "every database file ends 0600"; fi

  fixture d2
  if ${tighten vanishChmod} "$PWD/d2" 2>d2.err && [ "$(stat -c %a d2/database.sqlite)" = 600 ] && [ ! -e d2/database.sqlite-journal ]; then
    ok "a sidecar that vanishes before chmod is not an error"
  else bad "a sidecar that vanishes before chmod is not an error ($(cat d2.err))"; fi

  fixture d3
  if ${tighten noopChmod} "$PWD/d3" 2>d3.err; then
    bad "a database file left readable by others stops the setup"
  else ok "a database file left readable by others stops the setup"; fi

  [ "$fail" = 0 ] || exit 1
  touch "$out"
''
