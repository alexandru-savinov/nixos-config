{ pkgs }:
pkgs.runCommand "host-github-credential-tests"
{
  nativeBuildInputs = with pkgs; [ bash coreutils git gnugrep ];
} ''
  bash ${./host-github-credential.sh} ${../modules/services/host-github-credential.sh}
  touch "$out"
''
