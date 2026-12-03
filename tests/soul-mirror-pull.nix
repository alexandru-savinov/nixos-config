{ pkgs }:
pkgs.runCommand "soul-mirror-pull-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.rsync ];
} ''
  bash ${./soul-mirror-pull.sh}
  touch "$out"
''
