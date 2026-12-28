# Runs tests/svc-game.sh against hosts/sancta-choir/svc-game.sh (fake tailscale).
{ pkgs }:
pkgs.runCommand "svc-game-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.jq pkgs.util-linux ];
} ''
  bash ${./svc-game.sh} ${../hosts/sancta-choir/svc-game.sh} ${./fixtures/svc-game-serve-status-1.90.9.json} ${../hosts/sancta-choir/svc-game-lib.sh}
  touch $out
''
