#!/usr/bin/env bash
set -euo pipefail

script=${1:-scripts/pi-cache-miss.sh}
source "$script"

export LC_ALL=C
work=$(mktemp -d)
trap 'find "$work" -xdev -delete' EXIT
checks=0
regression_failures=0

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$1"; checks=$((checks + 1)); }
regression_failure() {
  printf 'FAIL: %s (%s)\n' "$1" "$2" >&2
  regression_failures=$((regression_failures + 1))
}

check_plan_status() {
  local description=$1 expected=$2 nix_rc=$3 fixture=$4
  local rc=0
  classify "$nix_rc" <"$fixture" || rc=$?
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
check_plan_status 'row 4: substituter HTTP 503' 2 0 "$work/503"
check_plan_status 'row 5: fresh requires kernel and firmware names' 2 0 "$work/no-sentinels"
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
[[ ${HEAVY_BUILDS[*]} == linux_rpi-bcm2712-6.12.47 ]] || fail 'heavy build names'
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

assert_argv() {
  local store=$1 attr=$2
  shift 2
  local i
  local -a expected=(nix build --dry-run --log-format raw --store "$store")
  expected+=(
    --option allow-import-from-derivation false
    --option accept-flake-config false --option substitute true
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
keys='nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI= cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY='
attr='/fixture/checkout#nixosConfigurations.rpi5.config.system.build.toplevel'
build_cmd '/tmp/fresh store' "$attr" "$substituters" "$keys"
assert_argv '/tmp/fresh store' "$attr" "${BUILD_CMD[@]}"
pass 'rows 1 and 7: fresh build argv forces substitution'

mkdir "$work/bin" "$work/tmp"
export PATH="$work/bin:$PATH" TMPDIR="$work/tmp"
PI_CACHE_PATH=$PATH
export FIXTURE_SETTINGS="$work/settings.json" FIXTURE_PLAN="$work/heavy"
export FIXTURE_CALLS="$work/calls" FIXTURE_MARKER='PI_CACHE_PRIVATE_MARKER_7A3'
cat >"$FIXTURE_SETTINGS" <<'EOF'
{
  "substituters": ["https://nixos-raspberrypi.cachix.org", "https://cache.nixos.org", "https://nixos-raspberrypi.cachix.org", "https://cache.nixos.org/"],
  "trusted-public-keys": [
    "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI=",
    "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=",
    "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
  ]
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
    [[ ${!#} == "${FIXTURE_FLAKE:-/fixture/checkout}#nixosConfigurations.rpi5.config.nix.settings" ]]
    [[ $5 == --store && $6 == /tmp/pi-cache-miss.????????/settings-store ]]
    [[ ${10} == --option && ${11} == accept-flake-config && ${12} == false ]]
    [[ ! ${TMPDIR+x} ]]
    cat "$FIXTURE_SETTINGS"
    ;;
  build)
    [[ $2 == --dry-run && $5 == --store ]]
    [[ $6 == /tmp/pi-cache-miss.????????/store && ! ${TMPDIR+x} ]]
    test -d "$6"
    [[ -z $(find "$6" -mindepth 1 -print) ]]
    mkdir "$6/source"
    touch "$6/source/flake.nix"
    chmod u-w "$6/source"
    printf '%s\n' nix "$@" >"$FIXTURE_CALLS.argv"
    cat "$FIXTURE_PLAN" >&2
    ;;
  *) exit 95 ;;
esac
EOF
} >"$work/bin/nix"
chmod +x "$work/bin/id" "$work/bin/nix"

capture_main() {
  rc=0
  : >"$FIXTURE_CALLS"
  main --flake /fixture/checkout "$@" rpi5 >"$work/stdout" 2>"$work/stderr" || rc=$?
}

check_rejected_option() {
  local description=$1
  shift
  capture_main "$@"
  if [[ $rc == 2 && ! -s $FIXTURE_CALLS && ! -s $work/stderr ]] &&
    grep -Fqx 'INCOMPLETE: unsupported arguments' "$work/stdout"; then
    pass "$description"
  else
    regression_failure "$description" "exit $rc"
  fi
}

check_rejected_option 'reject former target mode' --mode target
check_rejected_option 'reject former target store option' --target-store auto

check_rejected_setting() {
  local description=$1 setting=$2 entry=$3
  jq --arg setting "$setting" --arg entry "$entry" '.[$setting] += [$entry]' \
    "$FIXTURE_SETTINGS" >"$work/foreign-settings"
  FIXTURE_SETTINGS="$work/foreign-settings" capture_main
  if [[ $rc == 2 && $(cat "$FIXTURE_CALLS") == eval && ! -s $work/stderr ]] &&
    grep -Fqx 'pi-cache-miss: host cache settings are invalid or not allowlisted' "$work/stdout"; then
    pass "$description"
  else
    regression_failure "$description" "exit $rc"
  fi
}

check_rejected_setting 'reject unknown HTTPS substituter' substituters 'https://unknown.example'
check_rejected_setting 'reject SSH substituter' substituters 'ssh://example.invalid'
check_rejected_setting 'reject substituter with trust parameter' substituters 'https://cache.nixos.org?trusted=1'
check_rejected_setting 'reject a path below an allowlisted cache' substituters 'https://cache.nixos.org/other'
check_rejected_setting 'reject unknown cache key' trusted-public-keys 'unknown.example-1:Zml4dHVyZQ=='

mkdir "$work/foreign-parent"
chmod 777 "$work/foreign-parent"
TMPDIR="$work/foreign-parent"
capture_main
TMPDIR="$work/tmp"
store=$(sed -n '7p' "$FIXTURE_CALLS.argv" 2>/dev/null) || store=
if [[ $rc == 1 && $store == /tmp/pi-cache-miss.????????/store && ! -e ${store%/store} ]]; then
  pass 'ignore TMPDIR under a writable parent'
else
  regression_failure 'ignore TMPDIR under a writable parent' "exit $rc, wrong store path or cleanup status"
fi

printf '%s\n' \
  'case $0 in */nix|*/id) ;; *) printf "%s\n" PI_CACHE_STARTUP_MARKER >&2 ;; esac' >"$work/bash-env"
{
  printf '%s\n' 'evaluation warning: PI_CACHE_STDERR_MARKER'
  cat "$FIXTURE_PLAN"
} >"$work/private-plan"
: >"$FIXTURE_CALLS"
: >"$work/startup-markdown"
: >"$work/startup-github"
rc=0
env BASH_XTRACEFD=9 SHELLOPTS=xtrace BASH_ENV="$work/bash-env" \
  FIXTURE_PLAN="$work/private-plan" "$script" --flake /fixture/checkout \
  --markdown "$work/startup-markdown" --github-output "$work/startup-github" \
  --target-store PI_CACHE_ARGV_MARKER rpi5 >"$work/startup-out" 2>"$work/startup-err" \
  9>"$work/startup-trace" || rc=$?
if grep -Eq 'PI_CACHE_(STARTUP|STDERR|ARGV)_MARKER' "$work"/startup-{out,err,trace,markdown,github}; then
  regression_failure 'startup ignores Bash tracing and BASH_ENV' "exit $rc, private marker captured"
elif [[ $rc == 2 && ! -s $work/startup-err && ! -s $work/startup-trace && ! -s $FIXTURE_CALLS ]]; then
  pass 'startup ignores Bash tracing and BASH_ENV'
else
  regression_failure 'startup ignores Bash tracing and BASH_ENV' "exit $rc, unexpected startup behavior"
fi

rc=0
PI_CACHE_LIB=1 "$BASH" -p "$script" --invalid >"$work/stdout" 2>"$work/stderr" || rc=$?
if [[ $rc == 2 && ! -s $work/stderr ]]; then
  pass 'PI_CACHE_LIB cannot skip argument validation'
else
  regression_failure 'PI_CACHE_LIB cannot skip argument validation' "exit $rc"
fi

[[ $regression_failures == 0 ]] || exit 1

{
  printf '#!%s\n' "$BASH"
  printf '%s\n' 'printf "%s\n" PI_CACHE_PATH_MARKER; exit 97'
} >"$work/bin/bash"
chmod +x "$work/bin/bash"
rc=0
env 'BASH_FUNC_printf%%=() { command printf "%s\n" PI_CACHE_FUNCTION_MARKER; }' \
  'BASH_FUNC_pi_cache_clean_start%%=() { :; }' PI_CACHE_REEXEC=1 \
  PI_CACHE_PATH="$work/bin" "$script" --help >"$work/stdout" 2>"$work/stderr" || rc=$?
[[ $rc == 0 && ! -s $work/stderr ]] || fail 'executable startup with environment overrides'
grep -q '^Usage: pi-cache-miss.sh ' "$work/stdout" || fail 'executable help was skipped'
if grep -Eq 'PI_CACHE_(PATH|FUNCTION)_MARKER' "$work/stdout"; then
  fail 'executable ran an inherited shell or function'
fi
pass 'executable ignores PATH, exported functions and bootstrap overrides'

run_cli() {
  local expected=$1 rc=0
  shift
  : >"$FIXTURE_CALLS"
  : >"$work/github"
  main --flake /fixture/checkout --markdown "$work/markdown" \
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
assert_argv "${argv[6]}" "$attr" "${argv[@]}"
pass 'fresh CLI starts with an empty store and passes ordered, de-duplicated settings'

FIXTURE_UID=1000 FIXTURE_TRUST='root @wheel' FIXTURE_PLAN="$work/assembly" run_cli 0
grep -Fqx 'OK (fresh: blank Pi from caches) for rpi5' "$work/stdout" || fail 'OK headline'
[[ $(cat "$work/github") == $'miss=false\nfailed=false' ]] || fail 'OK GitHub outputs'
[[ $(cat "$FIXTURE_CALLS") == $'config\neval\nbuild' ]] || fail 'trusted group request sequence'
pass 'trusted group caller can check a fresh store'

FIXTURE_UID=1000 run_cli 2
grep -Fqx 'pi-cache-miss: not root or a trusted Nix user' "$work/stdout" || fail 'untrusted caller message'
[[ $(cat "$FIXTURE_CALLS") == config ]] || fail 'untrusted caller attempted evaluation'
pass 'CLI refuses an untrusted caller before evaluation'

for step in eval build; do
  FIXTURE_FLAKE="/fixture/checkout-$FIXTURE_MARKER" FIXTURE_FAILURE=$step \
    run_cli 2 --flake "/fixture/checkout-$FIXTURE_MARKER"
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

PI_CACHE_KEEP_STDERR="$work/kept-stderr" FIXTURE_FAILURE=build run_cli 2
[[ -s $work/kept-stderr ]] || fail 'kept stderr file missing'
[[ $(stat -c %a "$work/kept-stderr" 2>/dev/null || stat -f %Lp "$work/kept-stderr") == 600 ]] || fail 'kept stderr mode'
grep -Fqx "pi-cache-miss: raw Nix stderr kept at $work/kept-stderr (not printed)" "$work/stdout" || fail 'kept stderr notice'
for output in stdout stderr markdown github; do
  if grep -Fq "$FIXTURE_MARKER" "$work/$output"; then fail "private marker leaked to $output with keep"; fi
done
pass 'opt-in keeps raw stderr privately and still prints none of it'

check_rejected_stderr_path() {
  local description=$1 path=$2
  PI_CACHE_KEEP_STDERR="$path" capture_main
  [[ $rc == 2 && ! -s $FIXTURE_CALLS && ! -s $work/stderr ]] || fail "$description"
  grep -Fqx 'pi-cache-miss: unsafe or existing stderr output path' "$work/stdout" ||
    fail 'fixed unsafe stderr path message'
  pass "$description"
}

check_rejected_stderr_path 'reject stderr output in a writable parent' "$work/foreign-parent/stderr"
[[ ! -e $work/foreign-parent/stderr ]] || fail 'wrote stderr in a writable parent'
printf '%s\n' original >"$work/existing"
check_rejected_stderr_path 'reject an existing stderr file' "$work/existing"
[[ $(cat "$work/existing") == original ]] || fail 'overwrote existing stderr file'
ln -s "$work/missing" "$work/stderr-link"
check_rejected_stderr_path 'reject a dangling stderr symlink' "$work/stderr-link"
[[ ! -e $work/missing ]] || fail 'followed dangling stderr symlink'

capture_main --markdown "$work/foreign-parent/markdown" --github-output "$work/foreign-parent/github"
[[ $rc == 2 && ! -e $work/foreign-parent/markdown && ! -e $work/foreign-parent/github ]] ||
  fail 'reports in a writable parent'
pass 'reject report destinations in a writable parent'

(
  mkdir "$work/misconfigured-temp"
  chmod 755 "$work/misconfigured-temp"
  export FIXTURE_BAD_TEMP="$work/misconfigured-temp"
  {
    printf '#!%s\n' "$BASH"
    printf '%s\n' 'printf "%s\n" "$FIXTURE_BAD_TEMP"'
  } >"$work/bin/mktemp"
  chmod +x "$work/bin/mktemp"
  capture_main
  [[ $rc == 2 && ! -s $FIXTURE_CALLS && -z $(find "$FIXTURE_BAD_TEMP" -mindepth 1 -print) ]] ||
    fail 'wrong temporary directory mode allowed writes'
  grep -Fqx 'pi-cache-miss: private temporary directory setup failed' "$work/stdout" ||
    fail 'fixed temporary directory setup message'
)
pass 'reject a temporary directory with wrong permissions before writing'

printf '%s checks passed\n' "$checks"
