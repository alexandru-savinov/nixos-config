#!/usr/bin/env bash
# Tests for the argument checks in scripts/deploy.sh, scripts/install.sh
# and scripts/bootstrap.sh. Stubs for nix, nixos-rebuild and sudo record
# any call, so a refused case must exit 1 before any of them runs.
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

work=$(mktemp -d) || { echo 'error: could not allocate fixture workspace' >&2; exit 1; }
trap 'find "$work" -xdev -delete' EXIT
mkdir "$work/bin" || exit 1
# Absolute bash path: the Nix build sandbox has no /usr/bin/env.
bash_path=$(command -v bash)
for tool in nix nixos-rebuild sudo; do
    printf '#!%s\necho "%s" >>"%s/calls"\nexit 1\n' "$bash_path" "$tool" "$work" >"$work/bin/$tool"
    chmod +x "$work/bin/$tool"
done

pass=0
fail=0
failed_names=()
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
bad() { fail=$((fail + 1)); failed_names+=("$1"); echo "FAIL - $1"; }

# run SCRIPT ARGS... -> sets RC, OUT; the calls log starts empty
run() {
    local script=$1
    shift
    rm -f "$work/calls"
    OUT=$(PATH="$work/bin:$PATH" timeout 20 bash "$root/scripts/$script" "$@" </dev/null 2>&1)
    RC=$?
}

called() { [ -s "$work/calls" ]; }

# refused NAME MESSAGE SCRIPT ARGS...: exit 1, MESSAGE printed, no tool ran
refused() {
    local name=$1 msg=$2
    shift 2
    run "$@"
    if [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -qxF -- "$msg" && ! called; then
        ok "$name"
    else
        bad "$name (rc=$RC)"
    fi
}

host_msg='invalid host name'
pi_msg='Pi targets are switched by hand only: docs/rpi5-switch-cache-check.md'
flake_msg='invalid flake path'
ref_msg='invalid branch or ref'

for script in deploy.sh install.sh bootstrap.sh; do
    refused "$script refuses rpi5" "$pi_msg" "$script" rpi5
    refused "$script refuses rpi5-full" "$pi_msg" "$script" rpi5-full
    refused "$script refuses a percent-encoded host" "$host_msg" "$script" 'rpi5%2Dfull'
done

refused "deploy.sh refuses a fragment in the flake path" "$flake_msg" deploy.sh sancta-choir '.#rpi5-full'
refused "deploy.sh refuses an encoded fragment in the flake path" "$flake_msg" deploy.sh sancta-choir '.%23rpi5-full'
refused "deploy.sh refuses an option-shaped flake path" "$flake_msg" deploy.sh sancta-choir '-Iexample=/tmp'
refused "deploy.sh refuses a long-option flake path" "$flake_msg" deploy.sh sancta-choir '--log-format=raw'
refused "deploy.sh --yes refuses a fragment in the flake path" "$flake_msg" deploy.sh --yes sancta-choir 'github:o/r#rpi5-full'
for script in install.sh bootstrap.sh; do
    refused "$script refuses a fragment in the branch" "$ref_msg" "$script" sancta-choir 'main#rpi5-full'
    refused "$script refuses an encoded fragment in the branch" "$ref_msg" "$script" sancta-choir 'main%23rpi5-full'
done

# Controls: a plain second argument passes the checks.
run deploy.sh --yes sancta-choir .
if called && ! printf '%s\n' "$OUT" | grep -qxF -- "$flake_msg"; then
    ok "deploy.sh accepts a plain flake path"
else
    bad "deploy.sh accepts a plain flake path (rc=$RC)"
fi
run install.sh sancta-choir main
if called && ! printf '%s\n' "$OUT" | grep -qxF -- "$ref_msg"; then
    ok "install.sh accepts a plain branch"
else
    bad "install.sh accepts a plain branch (rc=$RC)"
fi
# bootstrap.sh stops at its root check when not root; the summary line
# shows it got past the argument checks.
run bootstrap.sh sancta-choir main
if printf '%s\n' "$OUT" | grep -qE '^  Branch: +main$' && ! printf '%s\n' "$OUT" | grep -qxF -- "$ref_msg"; then
    ok "bootstrap.sh accepts a plain branch"
else
    bad "bootstrap.sh accepts a plain branch (rc=$RC)"
fi

echo "passed: $pass, failed: $fail"
if [ "$fail" -ne 0 ]; then
    printf 'failed: %s\n' "${failed_names[@]}"
    exit 1
fi
