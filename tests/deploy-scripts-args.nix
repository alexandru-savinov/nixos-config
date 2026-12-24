# Runs tests/deploy-scripts-args-test.sh against the deploy, install and
# bootstrap scripts.
{ pkgs }:
pkgs.runCommand "deploy-scripts-args-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.findutils pkgs.gnugrep ];
} ''
  mkdir -p repo/tests repo/scripts
  cp ${./deploy-scripts-args-test.sh} repo/tests/deploy-scripts-args-test.sh
  cp ${../scripts/deploy.sh} repo/scripts/deploy.sh
  cp ${../scripts/install.sh} repo/scripts/install.sh
  cp ${../scripts/bootstrap.sh} repo/scripts/bootstrap.sh
  export HOME=$TMPDIR
  bash repo/tests/deploy-scripts-args-test.sh
  touch $out
''
