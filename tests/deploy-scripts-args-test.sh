#!/usr/bin/env bash
# Tests for the argument checks in scripts/deploy.sh, scripts/install.sh
# and scripts/bootstrap.sh. Stubs for nix, nixos-rebuild and sudo record
# every call, so a refused case must exit 1 before any of them runs.
#
# The scripts run under `env -i` with PATH set to the fixture directory
# only: it holds the stubs and links to the few utilities the scripts use
# before they stop, so no real nix, nixos-rebuild or sudo can be reached.
set -uo pipefail

# bootstrap.sh writes Nix configuration once it passes its root check, so
# this harness never runs as root.
if [ "$EUID" -eq 0 ]; then
    echo 'error: run this test as an unprivileged user' >&2
    exit 1
fi

fatal() { echo "error: fixture setup failed: $1" >&2; exit 1; }

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || fatal 'repository root'
bash_path=$(command -v bash) || fatal 'bash not found'

work=$(mktemp -d) || fatal 'workspace'
trap 'find "$work" -xdev -delete' EXIT
bin=$work/bin
mkdir "$bin" "$work/home" || fatal 'fixture directories'

# Each stub records its name and argv, %q-quoted, as one line in STUB_LOG
# (the path reaches the stub as data, never in its source). nix succeeds so
# the scripts reach their build step; nixos-rebuild and sudo fail.
for tool in nix nixos-rebuild sudo; do
    case $tool in nix) status=0 ;; *) status=1 ;; esac
    {
        printf '#!%s\n' "$bash_path" || exit 1
        printf '%s\n' '{ printf "%q" "${0##*/}"; printf " %q" "$@"; echo; } >>"$STUB_LOG"' || exit 1
        printf 'exit %s\n' "$status" || exit 1
    } >"$bin/$tool" || fatal "stub $tool"
    chmod +x "$bin/$tool" || fatal "chmod $tool"
done
# bootstrap.sh checks the architecture before its root check; report a
# supported one so the root check is reached on any build host.
{
    printf '#!%s\n' "$bash_path" && printf '%s\n' 'echo x86_64'
} >"$bin/uname" || fatal 'stub uname'
chmod +x "$bin/uname" || fatal 'chmod uname'
# The one utility the scripts call before they stop.
real_head=$(command -v head) || fatal 'head not found'
ln -s "$real_head" "$bin/head" || fatal 'link head'

child_path=$bin
echo "child PATH: $child_path"
# Children start bash with --norc --noprofile and stdin from /dev/null:
# bash reads ~/.bashrc when stdin is a socket (its remote-shell rule), and
# that file can put real tool directories back on PATH.
child_bash=("$bash_path" --norc --noprofile)
# Every recording tool must resolve into the fixture directory under the
# child environment before any case runs.
for tool in nix nixos-rebuild sudo uname; do
    resolved=$(env -i PATH="$child_path" "${child_bash[@]}" -c "command -v $tool" </dev/null) || resolved=
    [ "$resolved" = "$bin/$tool" ] || fatal "$tool resolves to '${resolved:-nothing}', not the stub"
done
echo "stub resolution: nix, nixos-rebuild, sudo, uname -> fixture dir"

pass=0
fail=0
failed_names=()
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
bad() { fail=$((fail + 1)); failed_names+=("$1"); echo "FAIL - $1"; }

# run [VAR=VALUE...] SCRIPT ARGS... -> sets RC, OUT; the calls log starts empty
run() {
    local extra=()
    while [[ $1 == *=* ]]; do extra+=("$1"); shift; done
    local script=$1
    shift
    rm -f "$work/calls"
    OUT=$(timeout 20 env -i PATH="$child_path" HOME="$work/home" STUB_LOG="$work/calls" "${extra[@]}" \
        "${child_bash[@]}" "$root/scripts/$script" "$@" </dev/null 2>&1)
    RC=$?
}

called() { [ -s "$work/calls" ]; }
# qline TOOL ARGS...: the stub log line for that call
qline() { printf '%q' "$1"; shift; printf ' %q' "$@"; }
# logged TOOL ARGS...: the calls log has exactly this call
logged() { [ -f "$work/calls" ] && grep -qxF -- "$(qline "$@")" "$work/calls"; }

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
# build with exactly the expected flake reference as one argument.
run deploy.sh test-host .
if logged nixos-rebuild build --flake '.#test-host' --max-jobs 1 --cores 1; then
    ok "deploy.sh builds .#test-host from a plain flake path"
else
    bad "deploy.sh builds .#test-host from a plain flake path (rc=$RC)"
fi
# Without /run/current-system/switch-inhibitors (absent in the build sandbox
# and before NixOS 26.11), deploy.sh refuses sancta-choir before any build.
# The sancta-choir switch guard's LOGIC. The harness cannot create
# /run/current-system, so the guard block is cut from each script by its
# markers, pointed at a fixture directory, and run for the three cases under
# env -i. This does not cover the scripts' real startup path: bash reads
# BASH_ENV and imported functions before the guard runs, so a caller who
# controls the environment can alter it (accepted residual,
# docs/sancta-choir-2611-boot-transition.md).
guard_msg='sancta-choir: the running generation has no switch-inhibitors; use a planned boot transition, not a switch (docs/sancta-choir-2611-boot-transition.md)'
for script in deploy.sh install.sh bootstrap.sh; do
    block=$(sed -n '/^# begin choir-switch-guard$/,/^# end choir-switch-guard$/p' "$root/scripts/$script")
    if [ "$(printf '%s\n' "$block" | grep -c 'current-system')" -lt 2 ]; then
        bad "$script has the choir switch guard block"
        continue
    fi
    for case in old-nixos new-nixos fresh-host; do
        cs=$work/cs-$case
        mkdir -p "$cs/run"
        case $case in
            old-nixos) mkdir -p "$cs/run/current-system" ;;
            new-nixos) mkdir -p "$cs/run/current-system" && : >"$cs/run/current-system/switch-inhibitors" ;;
            fresh-host) ;;
        esac
        out=$(env -i "${child_bash[@]}" -c "HOSTNAME=sancta-choir
${block//\/run\/current-system/$cs/run/current-system}
echo passed" </dev/null 2>&1)
        rc=$?
        case $case in
            old-nixos) want_rc=1 want=$guard_msg ;;
            *) want_rc=0 want=passed ;;
        esac
        if [ "$rc" -eq "$want_rc" ] && printf '%s\n' "$out" | grep -qxF -- "$want"; then
            ok "$script choir switch guard: $case"
        else
            bad "$script choir switch guard: $case (rc=$rc)"
        fi
    done
done
# The real scripts for sancta-choir, on whatever host runs this suite. The
# guard refuses exactly when /run/current-system exists without
# switch-inhibitors; otherwise each script goes on to its next step, which
# must be observed (in the build sandbox /run/current-system is absent).
if [ -e /run/current-system ] && [ ! -e /run/current-system/switch-inhibitors ]; then
    choir_refused=1
else
    choir_refused=0
fi
choir_real() { # NAME, then the check for a script that passed the guard
    local name=$1
    shift
    if [ "$choir_refused" -eq 1 ]; then
        if [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -qxF -- "$guard_msg" && ! called; then
            ok "$name: refused by the guard on this host"
        else
            bad "$name: refused by the guard on this host (rc=$RC)"
        fi
    elif "$@"; then
        ok "$name: passed the guard and reached the next step"
    else
        bad "$name: passed the guard and reached the next step (rc=$RC)"
    fi
}
run deploy.sh sancta-choir .
choir_real "deploy.sh sancta-choir" logged nixos-rebuild build --flake '.#sancta-choir' --max-jobs 1 --cores 1
run install.sh sancta-choir feature/x-1.2
choir_real "install.sh sancta-choir" logged sudo nixos-rebuild build \
    --flake 'github:alexandru-savinov/nixos-config/feature/x-1.2#sancta-choir' --max-jobs 1 --cores 1
run bootstrap.sh sancta-choir main
bootstrap_root_stop() {
    [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -qxF -- '  re-run as root with: sancta-choir main' && ! called
}
choir_real "bootstrap.sh sancta-choir" bootstrap_root_stop
# bootstrap.sh stops at its root check (the harness is never root). The
# retry hint names only the validated host and branch: a trailing argument
# never reaches it, even when echo would interpret backslashes.
run BASHOPTS=xpg_echo bootstrap.sh test-host main '\;id'
if [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -qxF -- '  re-run as root with: test-host main' \
    && ! printf '%s\n' "$OUT" | grep -qF -- ';id' && ! called; then
    ok "bootstrap.sh retry hint names only the validated host and branch"
else
    bad "bootstrap.sh retry hint names only the validated host and branch (rc=$RC)"
fi

echo "passed: $pass, failed: $fail"
if [ "$fail" -ne 0 ]; then
    printf 'failed: %s\n' "${failed_names[@]}"
    exit 1
fi
