# Runs tests/pi-cache-miss-test.sh (offline, stubbed caches and stores) against
# scripts/pi-cache-miss.sh and scripts/pi-cache-planner.py.
{ pkgs }:
pkgs.runCommand "pi-cache-miss-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.diffutils pkgs.findutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.jq pkgs.python3 ];
} ''
  mkdir -p repo/tests repo/scripts
  cp ${./pi-cache-miss-test.sh} repo/tests/pi-cache-miss-test.sh
  cp ${../scripts/pi-cache-miss.sh} repo/scripts/pi-cache-miss.sh
  cp ${../scripts/pi-cache-planner.py} repo/scripts/pi-cache-planner.py
  export HOME=$TMPDIR
  bash repo/tests/pi-cache-miss-test.sh
  touch $out
''
