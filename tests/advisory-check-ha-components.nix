# Regenerates modules/services/advisory-check-ha-components.json from the
# Home Assistant source with scripts/advisory-check-ha-components.py and fails
# on any difference: a hand edit (say, dropping "backup") or an HA bump without
# regenerating both fail here.
#
# src is the source the check builds from (the evaluating system's
# home-assistant.src); rpiSrc is rpi5-full's
# config.services.home-assistant.package.src. Both are fixed-output source
# fetches, so equal store paths mean identical content: the check refuses to
# run on a different source than the one rpi5-full deploys.
{ pkgs
, rpiSrc
, src ? pkgs.home-assistant.src
, json ? ../modules/services/advisory-check-ha-components.json
}:
assert pkgs.lib.assertMsg (src.outPath == rpiSrc.outPath)
  "advisory-check-ha-components: ${src.outPath} is not rpi5-full's Home Assistant source ${rpiSrc.outPath}";
pkgs.runCommand "advisory-check-ha-components"
{
  nativeBuildInputs = [ pkgs.python3 pkgs.diffutils ];
} ''
  python3 -I ${../scripts/advisory-check-ha-components.py} ${src} > generated.json
  if ! diff -u ${json} generated.json; then
    echo "FAIL: modules/services/advisory-check-ha-components.json differs from the generator's output for ${src}." >&2
    echo "Regenerate it: python3 -I scripts/advisory-check-ha-components.py <home-assistant src> > modules/services/advisory-check-ha-components.json" >&2
    exit 1
  fi
  echo "advisory-check-ha-components: committed JSON matches the generator"
  touch $out
''
