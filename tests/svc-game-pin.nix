# Runs tests/svc-game-pin.sh against the pin command, the real service script and the
# first-pin script (fake systemctl, tailscale and logger).
{ pkgs }:
pkgs.runCommand "svc-game-pin-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.jq pkgs.util-linux ];
} ''
  bash ${./svc-game-pin.sh} ${../hosts/sancta-choir} ${../scripts/svc-game-first-pin.sh}
  touch $out
''
