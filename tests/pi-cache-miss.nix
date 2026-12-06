{ pkgs }:
pkgs.runCommand "pi-cache-miss-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.gnused ];
} ''
  cp ${../hosts/rpi5/configuration.nix} ./rpi5-configuration.nix
  bash ${./pi-cache-miss-test.sh} ${../scripts/pi-cache-miss.sh} ./rpi5-configuration.nix
  touch "$out"
''
