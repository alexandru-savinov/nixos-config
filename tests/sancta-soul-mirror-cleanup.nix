{ pkgs }:
pkgs.runCommand "sancta-soul-mirror-cleanup-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils ];
} ''
  bash ${./sancta-soul-mirror-cleanup.sh} bash ${../modules/services/sancta-soul-mirror-cleanup.sh}
  touch "$out"
''
