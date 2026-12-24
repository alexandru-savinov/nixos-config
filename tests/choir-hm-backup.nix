# Runs choir's home-manager backup command the way home-manager calls it (one
# absolute path): the file moves aside and no earlier backup is ever replaced.
{ pkgs, backupCommand }:
pkgs.runCommand "choir-hm-backup-tests" { } ''
  cd "$(mktemp -d)"
  move() { ${backupCommand} "$1"; }

  for n in 1 2 3; do
    echo "content $n" >"$PWD/a file"
    move "$PWD/a file"
    test ! -e "a file"
  done
  test "$(cat "a file.hm-backup" "a file.hm-backup".~1~ "a file.hm-backup".~2~ | sort | tr '\n' ,)" = "content 1,content 2,content 3,"
  test "$(cat "a file.hm-backup")" = "content 3"

  # A directory in the way moves as a whole, also when a backup exists: never
  # into the older backup directory.
  for n in 1 2; do
    mkdir d; echo "dir $n" >d/f
    move "$PWD/d"
    test ! -e d
  done
  test "$(cat d.hm-backup/f)" = "dir 2"
  test "$(cat d.hm-backup.~1~/f)" = "dir 1"

  if move "$PWD/missing" 2>/dev/null; then echo "a failed move must not exit 0"; exit 1; fi
  touch $out
''
