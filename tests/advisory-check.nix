# Runs tests/advisory-check-test.sh against scripts/advisory-check.sh and
# the fixture files under tests/fixtures/advisory-check/, and
# tests/advisory-check-ha-components-test.sh against the generator.
{ pkgs }:
pkgs.runCommand "advisory-check-tests"
{
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.jq pkgs.findutils pkgs.python3 ];
} ''
  mkdir -p repo/tests/fixtures/advisory-check repo/scripts
  cp ${./advisory-check-test.sh} repo/tests/advisory-check-test.sh
  cp ${../scripts/advisory-check.sh} repo/scripts/advisory-check.sh
  cp ${./advisory-check-ha-components-test.sh} repo/tests/advisory-check-ha-components-test.sh
  cp ${../scripts/advisory-check-ha-components.py} repo/scripts/advisory-check-ha-components.py
  cp -r ${./fixtures/advisory-check}/. repo/tests/fixtures/advisory-check/
  export HOME=$TMPDIR
  bash repo/tests/advisory-check-test.sh
  bash repo/tests/advisory-check-ha-components-test.sh
  touch $out
''
