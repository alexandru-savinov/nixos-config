#!/usr/bin/env bash
# Tests for the argument checks in scripts/deploy.sh, scripts/install.sh
# and scripts/bootstrap.sh. Stubs for nix, nixos-rebuild and sudo record
# any call, so a refused case must exit 1 before any of them runs.
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# bootstrap.sh writes Nix configuration once it passes its root check, so
# this harness never runs as root.
if [ "$(id -u)" -eq 0 ]; then
    echo 'error: run this test as an unprivileged user' >&2
    exit 1
fi

work=$(mktemp -d) || { echo 'error: could not allocate fixture workspace' >&2; exit 1; }
trap 'find "$work" -xdev -delete' EXIT
mkdir "$work/bin" "$work/home" || exit 1
# The stubs get the log path as data (STUB_LOG), never inside their source.
# Each records its name and argv on one line. nix succeeds so the scripts
# reach their build step; nixos-rebuild and sudo fail so nothing proceeds.
# Absolute bash path: the Nix build sandbox has no /usr/bin/env.
bash_path=$(command -v bash)
for tool in nix nixos-rebuild sudo; do
    case $tool in nix) status=0 ;; *) status=1 ;; esac
    {
        printf '#!%s\n' "$bash_path"
        printf '%s\n' 'printf "%s" "${0##*/}" >>"$STUB_LOG"' 'printf " %s" "$@" >>"$STUB_LOG"' 'echo >>"$STUB_LOG"'
        printf 'exit %s\n' "$status"
    } >"$work/bin/$tool"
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
    OUT=$(HOME="$work/home" STUB_LOG="$work/calls" PATH="$work/bin:$PATH" \
        timeout 20 bash "$root/scripts/$script" "$@" </dev/null 2>&1)
    RC=$?
}

called() { [ -s "$work/calls" ]; }
# logged LINE: the calls log has exactly this line (tool and argv)
logged() { [ -f "$work/calls" ] && grep -qxF -- "$1" "$work/calls"; }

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
refused "deploy.sh refuses a query in the flake path" "$flake_msg" deploy.sh sancta-choir 'github:o/r?host=example.invalid'
refused "deploy.sh refuses shell syntax in the flake path" "$flake_msg" deploy.sh sancta-choir '.;id'
for script in install.sh bootstrap.sh; do
    refused "$script refuses a fragment in the branch" "$ref_msg" "$script" sancta-choir 'main#rpi5-full'
    refused "$script refuses an encoded fragment in the branch" "$ref_msg" "$script" sancta-choir 'main%23rpi5-full'
    refused "$script refuses a query in the branch" "$ref_msg" "$script" sancta-choir 'main?host=example.invalid'
    refused "$script refuses shell syntax in the branch" "$ref_msg" "$script" sancta-choir 'main;id'
    refused "$script refuses an option-shaped branch" "$ref_msg" "$script" sancta-choir '-main'
    refused "$script refuses a dot-dot branch" "$ref_msg" "$script" sancta-choir 'main/../x'
done

# Controls: a plain second argument passes the checks and reaches the
# build with exactly the expected flake reference.
run deploy.sh --yes sancta-choir .
if logged 'nixos-rebuild build --flake .#sancta-choir --max-jobs 1 --cores 1'; then
    ok "deploy.sh builds .#sancta-choir from a plain flake path"
else
    bad "deploy.sh builds .#sancta-choir from a plain flake path (rc=$RC)"
fi
run install.sh sancta-choir feature/x-1.2
if logged 'sudo nixos-rebuild build --flake github:alexandru-savinov/nixos-config/feature/x-1.2#sancta-choir --max-jobs 1 --cores 1'; then
    ok "install.sh builds the GitHub ref for a plain branch"
else
    bad "install.sh builds the GitHub ref for a plain branch (rc=$RC)"
fi
# bootstrap.sh stops at its architecture or root check (the harness is
# never root) before any tool runs; the summary line shows it got past the
# argument checks with the branch unchanged.
run bootstrap.sh sancta-choir main
if printf '%s\n' "$OUT" | grep -qE '^  Branch: +main$' \
    && ! printf '%s\n' "$OUT" | grep -qxF -- "$ref_msg" && ! called; then
    ok "bootstrap.sh accepts a plain branch"
else
    bad "bootstrap.sh accepts a plain branch (rc=$RC)"
fi

echo "passed: $pass, failed: $fail"
if [ "$fail" -ne 0 ]; then
    printf 'failed: %s\n' "${failed_names[@]}"
    exit 1
fi
