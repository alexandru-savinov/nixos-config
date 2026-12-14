# Regenerates modules/services/advisory-check-ha-components.json from the
# Home Assistant source with scripts/advisory-check-ha-components.py and fails
# on any difference: a hand edit (say, dropping "backup") or an HA bump without
# regenerating both fail here.
#
# rpiSrc is rpi5-full's config.services.home-assistant.package.src. rpi5-full
# does not follow this flake's nixpkgs, so the check never reads
# pkgs.home-assistant: it refetches rpiSrc's own owner/repo/tag with rpiSrc's
# fixed-output hash, using the evaluating system's fetcher. Same name, mode and
# hash give the same store path (substituted when cached), and a content
# mismatch fails the fetch, so the check always runs on exactly the source
# rpi5-full deploys.
{ pkgs
, rpiSrc
, src ? pkgs.fetchFromGitHub {
    inherit (rpiSrc) owner repo tag;
    hash = rpiSrc.outputHash;
  }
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
