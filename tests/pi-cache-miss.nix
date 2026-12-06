{ pkgs }:
pkgs.runCommand "pi-cache-miss-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.jq ];
} ''
  cp ${../scripts/pi-cache-miss.sh} ./pi-cache-miss.sh
  chmod u+w,+x ./pi-cache-miss.sh
  patchShebangs --build ./pi-cache-miss.sh
  bash ${./pi-cache-miss-test.sh} ./pi-cache-miss.sh
  touch "$out"
''
