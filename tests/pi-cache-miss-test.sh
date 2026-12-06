#!/usr/bin/env bash
set -euo pipefail

script=${1:-scripts/pi-cache-miss.sh}
configuration=${2:-hosts/rpi5/configuration.nix}
source "$script"

export LC_ALL=C
work=$(mktemp -d)
trap 'find "$work" -xdev -delete' EXIT
checks=0

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$1"; checks=$((checks + 1)); }
config_list() {
  sed -n "/^[[:space:]]*$1 = \\[$/,/^[[:space:]]*\\];$/ {
    / = \\[$/d
    /\\];$/d
    /^[[:space:]]*#/d
    /^[[:space:]]*$/d
    s/^[[:space:]]*\"\\([^\"]*\\)\"[[:space:]]*$/\\1/
    p
  }" "$configuration" | paste -sd ' ' -
}

[[ $(config_list substituters) == "${SUBSTITUTERS-}" ]] || fail 'substituters match the Pi configuration'
[[ $(config_list trusted-public-keys) == "${TRUSTED_PUBLIC_KEYS-}" ]] || fail 'trusted public keys match the Pi configuration'
pass 'approved cache URLs and trusted public keys match the Pi configuration'

kernel_drv=/nix/store/xcd409svjdd7ymvk0s4c2w66hwm242vj-linux_rpi-bcm2712-6.12.47.drv
kernel_out=/nix/store/pwy30a7siqrkki9r7xd1lksyv9fg4l1r-linux_rpi-bcm2712-6.12.47
firmware_drv=/nix/store/rlbhlwhh39wha58rm61bkiiwm6j7211j-raspberrypi-firmware-1.20250915.drv
firmware_out=/nix/store/q12w83z015pi1y0m6am7qmw1r73228sh-raspberrypi-firmware-1.20250915

check_plan_status() {
  local description=$1 expected=$2 nix_rc=$3 fixture=$4
  local rc=0
  classify "$nix_rc" "$kernel_drv" "$kernel_out" "$firmware_drv" "$firmware_out" <"$fixture" || rc=$?
  [[ $rc == "$expected" ]] || fail "$description (expected $expected, got $rc)"
  pass "$description"
}

cat >"$work/assembly" <<'EOF'
these 5 derivations will be built:
  /nix/store/ql4j44rlvj25p1dbpxx29bpclw0r8xlg-nixos-system-rpi5-25.11.drv
  /nix/store/ahajgxi30y3bzc56cz1j7jv5lkncqy96-initrd-linux_rpi-bcm2712-6.12.47.drv
  /nix/store/xcd409svjdd7ymvk0s4c2w66hwm242vj-linux_rpi-bcm2712-6.12.47-modules.drv
  /nix/store/bqdjcw5ij5ymfbm41dq230chk9hdhqff-linux_rpi-bcm2712-6.12.47-modules-shrunk.drv
  /nix/store/rlbhlwhh39wha58rm61bkiiwm6j7211j-raspberrypi-firmware-1.20250915-zstd.drv
these 2 paths will be fetched (132.10 MiB download, 241.58 MiB unpacked):
  /nix/store/pwy30a7siqrkki9r7xd1lksyv9fg4l1r-linux_rpi-bcm2712-6.12.47
  /nix/store/q12w83z015pi1y0m6am7qmw1r73228sh-raspberrypi-firmware-1.20250915
EOF
cat >"$work/no-sentinels" <<'EOF'
this derivation will be built:
  /nix/store/ql4j44rlvj25p1dbpxx29bpclw0r8xlg-nixos-system-rpi5-25.11.drv
this path will be fetched (2.57 MiB download, 7.00 MiB unpacked):
  /nix/store/bqdjcw5ij5ymfbm41dq230chk9hdhqff-busybox-1.37.0
EOF
cat >"$work/heavy" <<'EOF'
evaluation warning: example evaluation notice
warning: Git tree '/checkout/nixos-config' is dirty
warning: Git tree '/checkout/nixos-config' has uncommitted changes
warning: Using 'builtins.derivation' to create a derivation named 'options.json' that references the store path '/nix/store/ahajgxi30y3bzc56cz1j7jv5lkncqy96-source' without a proper context. The resulting derivation will not have a correct store reference, so this is unreliable and may stop working in the future.
this derivation will be built:
  /nix/store/xcd409svjdd7ymvk0s4c2w66hwm242vj-linux_rpi-bcm2712-6.12.47.drv
this path will be fetched (1.24 MiB download, 3.55 MiB unpacked):
  /nix/store/q12w83z015pi1y0m6am7qmw1r73228sh-raspberrypi-firmware-1.20250915
EOF

cat "$work/assembly" >"$work/503"
cat >>"$work/503" <<'EOF'
warning: unable to download 'https://nixos-raspberrypi.cachix.org/pwy30a7siqrkki9r7xd1lksyv9fg4l1r.narinfo': HTTP error 503
EOF
check_plan_status 'row 4: substituter HTTP 503' 2 0 "$work/503"
check_plan_status 'row 5: fresh requires kernel and firmware paths' 2 0 "$work/no-sentinels"
check_plan_status 'row 6: cheap local assembly with cached kernel and firmware' 0 0 "$work/assembly"
check_plan_status 'fresh rejects an empty plan' 2 0 /dev/null

cat "$work/assembly" >"$work/unknown"
cat >>"$work/unknown" <<'EOF'
don't know how to build these paths:
  /nix/store/rlbhlwhh39wha58rm61bkiiwm6j7211j-missing-reference
EOF
check_plan_status 'unknown store path' 2 0 "$work/unknown"

cat "$work/assembly" >"$work/extra"
printf '%s\n' '  unexpected extra text' >>"$work/extra"
check_plan_status 'unparseable extra line' 2 0 "$work/extra"

cat "$work/assembly" >"$work/untrusted-setting"
cat >>"$work/untrusted-setting" <<'EOF'
warning: ignoring the client-specified setting 'substituters', because it is a restricted setting and you are not a trusted user
EOF
check_plan_status 'ignored restricted setting' 2 0 "$work/untrusted-setting"
cat "$work/assembly" >"$work/untrusted-substituter"
cat >>"$work/untrusted-substituter" <<'EOF'
warning: ignoring untrusted substituter 'https://nixos-raspberrypi.cachix.org', you are not a trusted user.
EOF
check_plan_status 'ignored untrusted substituter' 2 0 "$work/untrusted-substituter"

check_plan_status 'heavy kernel with allowlisted warnings' 1 0 "$work/heavy"
check_plan_status 'non-zero dry-run exit with otherwise clean text' 2 17 "$work/assembly"

# Fresh mode evaluates into the empty store, so source copies precede the plan
# (seen live on the build host). Accepted only before the first plan header.
{
  printf '%s\n' "copying path '/nix/store/ahajgxi30y3bzc56cz1j7jv5lkncqy96-source' from 'https://cache.nixos.org'..."
  printf '%s\n' "copying path '/nix/store/ql4j44rlvj25p1dbpxx29bpclw0r8xlg-source' from 'https://nixos-raspberrypi.cachix.org'..."
  cat "$work/heavy"
} >"$work/eval-copies"
check_plan_status 'eval-time source copies before the plan' 1 0 "$work/eval-copies"
{
  cat "$work/heavy"
  printf '%s\n' "copying path '/nix/store/ahajgxi30y3bzc56cz1j7jv5lkncqy96-source' from 'https://cache.nixos.org'..."
} >"$work/late-copy"
check_plan_status 'source copy after a plan header' 2 0 "$work/late-copy"

unpack="unpacking 'github:example/input/0123456789abcdef0123456789abcdef01234567?narHash=sha256-example%3D' into the Git cache..."
{ printf '%s\n' "$unpack"; cat "$work/heavy"; } >"$work/eval-unpack"
check_plan_status 'cold Git cache unpacking before the plan' 1 0 "$work/eval-unpack"
{ cat "$work/heavy"; printf '%s\n' "$unpack"; } >"$work/late-unpack"
check_plan_status 'Git cache unpacking after a plan header' 2 0 "$work/late-unpack"

cat >"$work/count" <<'EOF'
this derivation will be built:
  /nix/store/xcd409svjdd7ymvk0s4c2w66hwm242vj-linux_rpi-bcm2712-6.12.47.drv
these 2 paths will be fetched (1.24 MiB download, 3.55 MiB unpacked):
  /nix/store/q12w83z015pi1y0m6am7qmw1r73228sh-raspberrypi-firmware-1.20250915
EOF
check_plan_status 'fetched count mismatch overrides a heavy build' 2 0 "$work/count"
sed '1s/5/6/' "$work/assembly" >"$work/count"
check_plan_status 'built count mismatch with both sentinels' 2 0 "$work/count"

cat >"$work/modules-only" <<'EOF'
this derivation will be built:
  /nix/store/xcd409svjdd7ymvk0s4c2w66hwm242vj-linux_rpi-bcm2712-6.12.47-modules.drv
this path will be fetched (1.24 MiB download, 3.55 MiB unpacked):
  /nix/store/q12w83z015pi1y0m6am7qmw1r73228sh-raspberrypi-firmware-1.20250915
EOF
check_plan_status 'modules alone do not satisfy the fresh kernel sentinel' 2 0 "$work/modules-only"

renamed_drv=${kernel_drv%%-*}-custom-board-kernel.drv
renamed_out=${kernel_out%%-*}-custom-board-kernel
sed "s|${kernel_drv}|$renamed_drv|" "$work/heavy" >"$work/renamed"
kernel_drv=$renamed_drv kernel_out=$renamed_out \
  check_plan_status 'renamed kernel in the build list is a miss' 1 0 "$work/renamed"
{
  sed '/^this path will be fetched /,$d' "$work/renamed"
  sed -n '/^these 2 paths/,$p' "$work/assembly"
} >"$work/lookalike"
kernel_drv=$renamed_drv kernel_out=$renamed_out \
  check_plan_status 'fetched lookalike cannot hide a real kernel build' 1 0 "$work/lookalike"
sed -n '/^these 2 paths/,$p' "$work/assembly" >"$work/fetched"
kernel_out="${kernel_drv%.drv}" \
  check_plan_status 'same-name output at another store path does not count' 2 0 "$work/fetched"
sed '1,2d' "$work/modules-only" >"$work/no-kernel"
check_plan_status 'kernel in neither list is incomplete' 2 0 "$work/no-kernel"

{
  printf '%s\n' 'this derivation will be built:' "  $firmware_drv"
  printf '%s\n' 'this path will be fetched (1.00 MiB download, 2.00 MiB unpacked):' "  $kernel_out"
} >"$work/firmware-miss"
check_plan_status 'firmware derivation in the build list is a miss' 1 0 "$work/firmware-miss"
sed '3,4d' "$work/firmware-miss" >"$work/firmware-only"
check_plan_status 'firmware miss takes precedence over missing kernel evidence' 1 0 "$work/firmware-only"

{
  printf '%s\n' 'this derivation will be built:' \
    '  /nix/store/xcd409svjdd7ymvk0s4c2w66hwm242vj-linux-firmware-extra.drv'
  sed -n '/^these 2 paths/,$p' "$work/assembly"
} >"$work/other-heavy"
check_plan_status 'other heavy builds do not change the verdict' 0 0 "$work/other-heavy"
[[ ${HEAVY_BUILDS[*]} == linux-firmware-extra ]] || fail 'other heavy builds are labeled'

mkdir "$work/bin" "$work/tmp"
export PATH="$work/bin:$PATH" TMPDIR="$work/tmp"
export FIXTURE_PLAN="$work/heavy" FIXTURE_CALLS="$work/calls"
export FIXTURE_MARKER='PI_CACHE_PRIVATE_MARKER_7A3'
export FIXTURE_REF="/fixture/$FIXTURE_MARKER#nixosConfigurations.rpi5-full.config"
export FIXTURE_SUBS="$(config_list substituters)" FIXTURE_KEYS="$(config_list trusted-public-keys)"
export FIXTURE_SENTINELS="$work/sentinels"
printf '%s\n' "$kernel_drv" "$kernel_out" "$firmware_drv" "$firmware_out" >"$FIXTURE_SENTINELS"
cat >"$work/lock-error" <<EOF_LOCK
error: flake 'path:/fixture/$FIXTURE_MARKER' requires lock file changes but they're not allowed due to '--no-update-lock-file'
EOF_LOCK
export FIXTURE_LOCK_ERROR="$work/lock-error"
{
  printf '#!%s\n' "$BASH"
  cat <<'EOF_NIX'
set -euo pipefail
step=$1
shift
printf '%s\n' "$step" >>"$FIXTURE_CALLS"
case "$step" in
  eval)
    [[ $1 == --raw && $2 == --apply ]]
    [[ $3 == *'config.boot.kernelPackages.kernel'* &&
       $3 == *'config.boot.loader.raspberry-pi.firmwarePackage'* ]]
    shift 3
    ;;
  build)
    [[ $1 == --dry-run ]]
    shift
    ;;
  *) exit 95 ;;
esac
[[ $1 == --log-format && $2 == raw && $3 == --store ]]
store=$4
shift 4
[[ $store == "$(cd -P -- "$TMPDIR" && pwd -P)"/pi-cache-miss.*/store && -d $store ]]
locked=false
if [[ $1 == --no-update-lock-file ]]; then
  locked=true
  shift
fi
for option in "substituters=$FIXTURE_SUBS" "trusted-public-keys=$FIXTURE_KEYS" \
  'substitute=true' 'narinfo-cache-positive-ttl=0' 'narinfo-cache-negative-ttl=0' \
  'allow-import-from-derivation=false' 'accept-flake-config=false'; do
  [[ $1 == --option && $2 == "${option%%=*}" && $3 == "${option#*=}" ]]
  shift 3
done
[[ $# == 2 && $1 == -- ]]
if [[ $step == eval ]]; then
  [[ $2 == "$FIXTURE_REF" && -z $(find "$store" -mindepth 1 -print) ]]
  mkdir "$store/source"
  touch "$store/source/flake.nix"
  chmod u-w "$store/source"
else
  [[ $2 == "$FIXTURE_REF.system.build.toplevel" && -f $store/source/flake.nix ]]
fi
if [[ $step == "${FIXTURE_LOCK_REFUSAL:-}" && $locked == true ]]; then
  cat "$FIXTURE_LOCK_ERROR" >&2
  exit 19
fi
if [[ $step == "${FIXTURE_FAILURE:-}" ]]; then
  printf '%s\n' "$FIXTURE_MARKER" "$@" >&2
  printf '%s\n' "$FIXTURE_MARKER"
  exit 23
fi
if [[ $step == eval ]]; then
  cat "$FIXTURE_SENTINELS"
else
  cat "$FIXTURE_PLAN" >&2
fi
EOF_NIX
} >"$work/bin/nix"
chmod +x "$work/bin/nix"

run_cli() {
  local description=$1 expected=$2 rc=0
  : >"$FIXTURE_CALLS"
  "$BASH" "$script" --flake "${FIXTURE_REF%%#*}" rpi5-full \
    >"$work/stdout" 2>"$work/stderr" || rc=$?
  [[ $rc == "$expected" ]] || fail "$description (expected $expected, got $rc)"
  [[ ! -s $work/stderr ]] || fail "$description wrote to stderr"
  [[ -z $(find "$TMPDIR" -mindepth 1 -print) ]] || fail "$description left temporary files"
  if grep -Fq "$FIXTURE_MARKER" "$work/stdout"; then fail "$description leaked private output"; fi
}

description='eval and dry-run share a fresh store and use only approved cache options'
run_cli "$description" 1
[[ $(cat "$FIXTURE_CALLS") == $'eval\nbuild' ]] || fail "$description"
grep -Fqx 'MISS (fresh: blank Pi from caches) for rpi5-full' "$work/stdout" || fail 'MISS headline'
grep -Fqx 'Missing from caches: kernel' "$work/stdout" || fail 'missing kernel label'
grep -Fq 'signatures are not verified by a dry run' "$work/stdout" || fail 'signature limit'
pass "$description"

FIXTURE_PLAN="$work/assembly" run_cli 'cached kernel and firmware' 0
grep -Fqx 'OK (fresh: blank Pi from caches) for rpi5-full' "$work/stdout" || fail 'OK headline'
pass 'CLI reports OK for cached kernel and firmware'

for step in eval build; do
  description="lockfile refusal during $step"
  FIXTURE_LOCK_REFUSAL=$step run_cli "$description" 2
  grep -Fqx 'INCOMPLETE (fresh: blank Pi from caches) for rpi5-full' "$work/stdout" || fail 'INCOMPLETE headline'
  grep -Fqx 'pi-cache-miss: lock file update refused (exit 19)' "$work/stdout" || fail "$description message"
  if [[ $step == eval ]]; then
    [[ $(cat "$FIXTURE_CALLS") == eval ]] || fail 'dry run after lockfile refusal during eval'
  fi
  pass "$description"
done

for step in eval build; do
  description="argv and raw output are private when $step fails"
  FIXTURE_FAILURE=$step run_cli "$description" 2
  if [[ $step == eval ]]; then
    grep -Fqx 'pi-cache-miss: sentinel evaluation failed (exit 23)' "$work/stdout" || fail 'fixed evaluation error'
  else
    grep -Fqx 'pi-cache-miss: dry-run failed (exit 23)' "$work/stdout" || fail 'fixed dry-run error'
  fi
  pass "$description"
done

for option in --mode --target-store; do
  rc=0
  : >"$FIXTURE_CALLS"
  "$BASH" "$script" "$option" target rpi5-full >"$work/stdout" 2>"$work/stderr" || rc=$?
  [[ $rc == 2 && ! -s $FIXTURE_CALLS && ! -s $work/stderr ]] || fail "reject former option $option"
  grep -Fqx 'INCOMPLETE: unsupported arguments' "$work/stdout" || fail 'fixed argument error'
  pass "reject former option $option"
done

printf '%s checks passed\n' "$checks"
