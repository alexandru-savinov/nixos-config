{ pkgs }:
pkgs.runCommand "pi-cache-miss-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.jq ];
} ''
  bash ${./pi-cache-miss-test.sh} ${../scripts/pi-cache-miss.sh}
  touch "$out"
''
