{ pkgs }:

pkgs.runCommand "review-secret-gate-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.diffutils pkgs.git pkgs.gitleaks pkgs.gnugrep pkgs.gnused ];
} ''
  bash ${./review-secret-gate-test.sh} ${../scripts/ci/review-secret-gate.sh} ${../.gitleaks.toml}
  touch "$out"
''
