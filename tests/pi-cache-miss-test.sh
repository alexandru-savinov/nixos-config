#!/usr/bin/env bash
set -euo pipefail

script=${1:-scripts/pi-cache-miss.sh}
PI_CACHE_LIB=1 source "$script"
unset PI_CACHE_LIB

export LC_ALL=C
work=$(mktemp -d)
trap 'find "$work" -xdev -delete' EXIT
checks=0

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$1"; checks=$((checks + 1)); }

check_plan_status() {
  local description=$1 expected=$2 nix_rc=$3 mode=$4 fixture=$5
  local rc=0
  classify "$nix_rc" "$mode" <"$fixture" || rc=$?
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
check_plan_status 'row 4: substituter HTTP 503' 2 0 fresh "$work/503"
check_plan_status 'row 5: fresh requires kernel and firmware names' 2 0 fresh "$work/no-sentinels"
check_plan_status 'row 6: cheap local assembly with cached kernel and firmware' 0 0 fresh "$work/assembly"
check_plan_status 'target skips the name-drift check' 0 0 target "$work/no-sentinels"
check_plan_status 'target already has everything' 0 0 target /dev/null
check_plan_status 'fresh rejects an empty plan' 2 0 fresh /dev/null

cat "$work/assembly" >"$work/unknown"
cat >>"$work/unknown" <<'EOF'
don't know how to build these paths:
  /nix/store/rlbhlwhh39wha58rm61bkiiwm6j7211j-missing-reference
EOF
check_plan_status 'unknown store path' 2 0 fresh "$work/unknown"

cat "$work/assembly" >"$work/extra"
printf '%s\n' '  unexpected extra text' >>"$work/extra"
check_plan_status 'unparseable extra line' 2 0 fresh "$work/extra"

cat "$work/assembly" >"$work/untrusted-setting"
cat >>"$work/untrusted-setting" <<'EOF'
warning: ignoring the client-specified setting 'substituters', because it is a restricted setting and you are not a trusted user
EOF
check_plan_status 'ignored restricted setting' 2 0 fresh "$work/untrusted-setting"
cat "$work/assembly" >"$work/untrusted-substituter"
cat >>"$work/untrusted-substituter" <<'EOF'
warning: ignoring untrusted substituter 'https://nixos-raspberrypi.cachix.org', you are not a trusted user.
EOF
check_plan_status 'ignored untrusted substituter' 2 0 fresh "$work/untrusted-substituter"

check_plan_status 'heavy kernel with allowlisted warnings' 1 0 fresh "$work/heavy"
[[ ${HEAVY_BUILDS[*]} == linux_rpi-bcm2712-6.12.47 ]] || fail 'heavy build names'
check_plan_status 'non-zero dry-run exit with otherwise clean text' 2 17 fresh "$work/assembly"

# Fresh mode evaluates into the empty store, so source copies precede the plan
# (seen live on the build host). Accepted only before the first plan header.
{
  printf '%s\n' "copying path '/nix/store/ahajgxi30y3bzc56cz1j7jv5lkncqy96-source' from 'https://cache.nixos.org'..."
  printf '%s\n' "copying path '/nix/store/ql4j44rlvj25p1dbpxx29bpclw0r8xlg-source' from 'https://nixos-raspberrypi.cachix.org'..."
  cat "$work/heavy"
} >"$work/eval-copies"
check_plan_status 'eval-time source copies before the plan' 1 0 fresh "$work/eval-copies"
{
  cat "$work/heavy"
  printf '%s\n' "copying path '/nix/store/ahajgxi30y3bzc56cz1j7jv5lkncqy96-source' from 'https://cache.nixos.org'..."
} >"$work/late-copy"
check_plan_status 'source copy after a plan header' 2 0 fresh "$work/late-copy"

cat >"$work/count" <<'EOF'
this derivation will be built:
  /nix/store/xcd409svjdd7ymvk0s4c2w66hwm242vj-linux_rpi-bcm2712-6.12.47.drv
these 2 paths will be fetched (1.24 MiB download, 3.55 MiB unpacked):
  /nix/store/q12w83z015pi1y0m6am7qmw1r73228sh-raspberrypi-firmware-1.20250915
EOF
check_plan_status 'fetched count mismatch overrides a heavy build' 2 0 fresh "$work/count"
printf '%s\n' 'these 2 derivations will be built:' \
  '  /nix/store/ql4j44rlvj25p1dbpxx29bpclw0r8xlg-nixos-system-rpi5-25.11.drv' >"$work/count"
check_plan_status 'built count mismatch in target mode' 2 0 target "$work/count"

cat >"$work/modules-only" <<'EOF'
this derivation will be built:
  /nix/store/xcd409svjdd7ymvk0s4c2w66hwm242vj-linux_rpi-bcm2712-6.12.47-modules.drv
this path will be fetched (1.24 MiB download, 3.55 MiB unpacked):
  /nix/store/q12w83z015pi1y0m6am7qmw1r73228sh-raspberrypi-firmware-1.20250915
EOF
check_plan_status 'modules alone do not satisfy the fresh kernel sentinel' 2 0 fresh "$work/modules-only"

assert_argv() {
  local store=$1 eval_store=$2 attr=$3
  shift 3
  local i
  local -a expected=(nix build --dry-run --log-format raw --store "$store")
  if [[ $eval_store == yes ]]; then expected+=(--eval-store auto); fi
  expected+=(
    --option allow-import-from-derivation false
    --option narinfo-cache-positive-ttl 0 --option narinfo-cache-negative-ttl 0
    --option substituters "$substituters" --option trusted-public-keys "$keys" -- "$attr"
  )
  [[ $# == "${#expected[@]}" ]] || fail 'build argv argument count'
  for ((i=0; i<${#expected[@]}; i++)); do
    [[ $1 == "${expected[i]}" ]] || fail "build argv at index $i"
    shift
  done
}

substituters='https://nixos-raspberrypi.cachix.org https://cache.nixos.org'
keys='vendor.example-1:Zml4dHVyZQ== cache.nixos.org-1:Zml4dHVyZQ=='
attr='/fixture/checkout#nixosConfigurations.rpi5.config.system.build.toplevel'
for store in '/tmp/fresh store' 'ssh-ng://root@rpi5' auto; do
  # No separate eval store: the planned .drv files must exist in the checked store.
  eval_store=no
  build_cmd "$store" "$attr" "$substituters" "$keys"
  assert_argv "$store" "$eval_store" "$attr" "${BUILD_CMD[@]}"
  pass "rows 1 and 7: build argv for $store"
done

mkdir "$work/bin" "$work/tmp"
export PATH="$work/bin:$PATH" TMPDIR="$work/tmp"
export FIXTURE_SETTINGS="$work/settings.json" FIXTURE_PLAN="$work/heavy"
export FIXTURE_CALLS="$work/calls" FIXTURE_MARKER='PI_CACHE_PRIVATE_MARKER_7A3'
cat >"$FIXTURE_SETTINGS" <<'EOF'
{
  "substituters": ["https://nixos-raspberrypi.cachix.org", "https://cache.nixos.org", "https://nixos-raspberrypi.cachix.org"],
  "trusted-public-keys": ["vendor.example-1:Zml4dHVyZQ==", "cache.nixos.org-1:Zml4dHVyZQ==", "vendor.example-1:Zml4dHVyZQ=="]
}
EOF
{
  printf '#!%s\n' "$BASH"
  cat <<'EOF'
case "$1" in
  -u) printf '%s\n' "${FIXTURE_UID:-0}" ;;
  -un) printf '%s\n' 'operator' ;;
  -Gn) printf '%s\n' 'staff wheel' ;;
  *) exit 95 ;;
esac
EOF
} >"$work/bin/id"
{
  printf '#!%s\n' "$BASH"
  cat <<'EOF'
set -euo pipefail
printf '%s\n' "$1" >>"$FIXTURE_CALLS"
if [[ $1 == "${FIXTURE_FAILURE:-}" ]]; then
  printf '%s\n' "$FIXTURE_MARKER" "$@" >&2
  printf '%s\n' "$FIXTURE_MARKER"
  exit 23
fi
case "$1" in
  config)
    [[ $# == 3 && $2 == show && $3 == trusted-users ]]
    printf '%s\n' "${FIXTURE_TRUST:-root}"
    ;;
  eval)
    [[ ${!#} == /fixture/checkout#nixosConfigurations.rpi5.config.nix.settings ]]
    cat "$FIXTURE_SETTINGS"
    ;;
  build)
    [[ $2 == --dry-run && $5 == --store ]]
    if [[ $6 == "$TMPDIR/"* ]]; then
      test -d "$6"
      shopt -s nullglob dotglob
      entries=("$6"/*)
      [[ ${#entries[@]} == 0 ]]
      mkdir "$6/source"
      touch "$6/source/flake.nix"
      chmod u-w "$6/source"
    fi
    printf '%s\n' nix "$@" >"$FIXTURE_CALLS.argv"
    cat "$FIXTURE_PLAN" >&2
    ;;
  *) exit 95 ;;
esac
EOF
} >"$work/bin/nix"
chmod +x "$work/bin/id" "$work/bin/nix"

run_cli() {
  local expected=$1 rc=0
  shift
  : >"$FIXTURE_CALLS"
  : >"$work/github"
  "$BASH" "$script" --flake /fixture/checkout --markdown "$work/markdown" \
    --github-output "$work/github" "$@" rpi5 >"$work/stdout" 2>"$work/stderr" || rc=$?
  [[ $rc == "$expected" ]] || fail "CLI expected $expected, got $rc"
  [[ ! -s $work/stderr ]] || fail 'CLI wrote to stderr'
  [[ -z $(find "$TMPDIR" -mindepth 1 -print) ]] || fail 'private temporary files remained'
  local output
  for output in stdout markdown; do
    grep -Fq 'signatures are not verified by a dry run' "$work/$output" ||
      fail "signature limit missing from $output"
  done
}

run_cli 1
grep -Fqx 'MISS (fresh: blank Pi from caches) for rpi5' "$work/stdout" || fail 'fresh headline'
grep -Fqx -- '- linux_rpi-bcm2712-6.12.47' "$work/markdown" || fail 'heavy build in Markdown'
[[ $(cat "$work/github") == $'miss=true\nfailed=false' ]] || fail 'MISS GitHub outputs'
argv=()
while IFS= read -r arg; do argv+=("$arg"); done <"$FIXTURE_CALLS.argv"
assert_argv "${argv[6]}" no "$attr" "${argv[@]}"
pass 'fresh CLI starts with an empty store and passes ordered, de-duplicated settings'

FIXTURE_UID=1000 FIXTURE_TRUST='root @wheel' FIXTURE_PLAN=/dev/null run_cli 0 --mode target
grep -Fqx 'OK (target: ssh-ng://root@rpi5) for rpi5' "$work/stdout" || fail 'target headline'
grep -Fq 'paths already present in the target store are omitted' "$work/markdown" || fail 'target drift note'
[[ $(cat "$work/github") == $'miss=false\nfailed=false' ]] || fail 'OK GitHub outputs'
argv=()
while IFS= read -r arg; do argv+=("$arg"); done <"$FIXTURE_CALLS.argv"
assert_argv ssh-ng://root@rpi5 no "$attr" "${argv[@]}"
pass 'trusted group caller and default remote target'

FIXTURE_UID=1000 run_cli 2
grep -Fqx 'pi-cache-miss: not root or a trusted Nix user' "$work/stdout" || fail 'untrusted caller message'
[[ $(cat "$FIXTURE_CALLS") == config ]] || fail 'untrusted caller attempted evaluation'
pass 'CLI refuses an untrusted caller before evaluation'

for step in eval build; do
  FIXTURE_FAILURE=$step run_cli 2 --mode target \
    --target-store "ssh-ng://root@rpi5?secret=$FIXTURE_MARKER"
  [[ $(cat "$work/github") == $'miss=false\nfailed=true' ]] || fail 'INCOMPLETE GitHub outputs'
  for output in stdout stderr markdown github; do
    if grep -Fq "$FIXTURE_MARKER" "$work/$output"; then fail "private marker leaked to $output"; fi
  done
  if [[ $step == eval ]]; then
    grep -Fqx 'pi-cache-miss: host settings evaluation failed (exit 23)' "$work/stdout" ||
      fail 'fixed settings evaluation error'
  else
    grep -Fqx 'pi-cache-miss: dry-run failed (exit 23)' "$work/stdout" || fail 'fixed dry-run error'
  fi
  pass "argv and raw output are private when $step fails"
done

PI_CACHE_KEEP_STDERR="$work/kept-stderr" FIXTURE_FAILURE=build run_cli 2 --mode target \
  --target-store "ssh-ng://root@rpi5?secret=$FIXTURE_MARKER"
[[ -s $work/kept-stderr ]] || fail 'kept stderr file missing'
[[ $(stat -c %a "$work/kept-stderr" 2>/dev/null || stat -f %Lp "$work/kept-stderr") == 600 ]] || fail 'kept stderr mode'
grep -Fqx "pi-cache-miss: raw Nix stderr kept at $work/kept-stderr (not printed)" "$work/stdout" || fail 'kept stderr notice'
for output in stdout stderr markdown github; do
  if grep -Fq "$FIXTURE_MARKER" "$work/$output"; then fail "private marker leaked to $output with keep"; fi
done
pass 'opt-in keeps raw stderr privately and still prints none of it'

printf '%s checks passed\n' "$checks"
