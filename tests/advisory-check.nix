# Runs tests/advisory-check-test.sh against scripts/advisory-check.sh and
# the fixture files under tests/fixtures/advisory-check/.
{ pkgs }:
pkgs.runCommand "advisory-check-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.jq ];
} ''
  mkdir -p repo/tests/fixtures/advisory-check repo/scripts
  cp ${./advisory-check-test.sh} repo/tests/advisory-check-test.sh
  cp ${../scripts/advisory-check.sh} repo/scripts/advisory-check.sh
  cp -r ${./fixtures/advisory-check}/. repo/tests/fixtures/advisory-check/
  export HOME=$TMPDIR
  bash repo/tests/advisory-check-test.sh
  touch $out
''
