# Runs tests/rpi5-gate-test.sh: the failure-injection test of scripts/rpi5-gate.sh
# (stubbed git, nix, nix-store, nix-env and sudo; a fake store and firmware).
{ pkgs }:
pkgs.runCommand "rpi5-gate-tests"
{
  nativeBuildInputs = [
    pkgs.bash
    pkgs.coreutils
    pkgs.diffutils
    pkgs.findutils
    pkgs.gawk
    pkgs.gnugrep
    pkgs.gnused
    pkgs.jq
    pkgs.util-linux
  ];
} ''
  export HOME=$TMPDIR
  cp ${../scripts/rpi5-gate.sh} rpi5-gate.sh
  bash ${./rpi5-gate-test.sh} "$PWD/rpi5-gate.sh" ${./fixtures/rpi5-gate}
  touch $out
''
