# The n8n secret reader: trims like systemd's EnvironmentFile parser, and fails
# (non-zero, no output) on a missing, unreadable, empty or blank-only file, so no
# caller can export an empty key.
{ pkgs }:
let
  reader = import ../modules/services/n8n-read-secret.nix { inherit pkgs; };
in
pkgs.runCommand "n8n-read-secret-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils ];
} ''
  fail=0
  ok() { echo "ok:   $1"; }
  bad() { echo "FAIL: $1"; fail=1; }
  expect_value() { # name file expected
    if got=$(${reader} "$2" 2>/dev/null) && [ "$got" = "$3" ]; then ok "$1"; else bad "$1 (got rc=$? out=[$got])"; fi
  }
  expect_failure() { # name file
    if got=$(${reader} "$2" 2>/dev/null); then bad "$1 (exit 0, out=[$got])"
    elif [ -n "$got" ]; then bad "$1 (printed output on failure)"
    else ok "$1"; fi
  }
  printf '  abc123 \t\r\n' > padded
  printf 'abc123' > plain
  : > empty
  printf ' \t\r\n\n' > blank
  printf 'abc123' > unreadable; chmod 000 unreadable
  expect_value "padded value is trimmed" padded abc123
  expect_value "plain value is unchanged" plain abc123
  expect_failure "missing file fails" ./does-not-exist
  expect_failure "unreadable file fails" unreadable
  expect_failure "empty file fails" empty
  expect_failure "blank-only file fails" blank
  [ "$fail" = 0 ] || exit 1
  touch "$out"
''
