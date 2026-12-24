#!/usr/bin/env bash
# Fixtures for scripts/ci/check-partition.jq. Run: bash scripts/ci/check-partition-test.sh
set -euo pipefail
cd "$(dirname "$0")"
filter=check-partition.jq
fail=0

vm='"agterm-sancta-scope":"vm-test-run-agterm-sancta-scope","errorflow-alert-vm":"vm-test-run-errorflow-alert","soc-audit-vm":"vm-test-run-soc-audit"'
vm_names='"agterm-sancta-scope","errorflow-alert-vm","soc-audit-vm"'

# expect_reject LABEL JSON: the filter must fail.
expect_reject() {
    if jq -ce -f "$filter" <<<"$2" >/dev/null 2>&1; then
        echo "FAIL: $1 was accepted"
        fail=1
    else
        echo "ok: $1 rejected"
    fi
}

ok_input="{\"names\":[\"a\",$vm_names],\"derivations\":{\"a\":\"a-test\",$vm}}"
if out=$(jq -ce -f "$filter" <<<"$ok_input"); then
    want='{"vm":[".#.checks.x86_64-linux.agterm-sancta-scope^*",".#.checks.x86_64-linux.errorflow-alert-vm^*",".#.checks.x86_64-linux.soc-audit-vm^*"],"other":[".#.checks.x86_64-linux.a^*"]}'
    if [ "$out" = "$want" ]; then
        echo "ok: valid input gives root-anchored selectors"
    else
        echo "FAIL: unexpected output: $out"
        fail=1
    fi
    if jq -e 'all(.vm[], .other[]; startswith(".#.checks.x86_64-linux."))' <<<"$out" >/dev/null; then
        echo "ok: every selector starts with .#.checks."
    else
        echo "FAIL: a selector is not root-anchored"
        fail=1
    fi
else
    echo "FAIL: valid input was rejected"
    fail=1
fi

expect_reject "empty check list" '{"names":[],"derivations":{}}'
expect_reject "name with a trailing newline" "{\"names\":[\"a\\n\",$vm_names],\"derivations\":{\"a\\n\":\"a-test\",$vm}}"
expect_reject "name with a space" "{\"names\":[\"a b\",$vm_names],\"derivations\":{\"a b\":\"a-test\",$vm}}"
expect_reject "name with a dot" "{\"names\":[\"a.b\",$vm_names],\"derivations\":{\"a.b\":\"a-test\",$vm}}"
expect_reject "check missing from the derivation map" "{\"names\":[\"a\",\"z\",$vm_names],\"derivations\":{\"a\":\"a-test\",$vm}}"
expect_reject "known VM check not a VM test" "{\"names\":[\"a\",$vm_names],\"derivations\":{\"a\":\"a-test\",\"agterm-sancta-scope\":\"vm-test-run-agterm-sancta-scope\",\"errorflow-alert-vm\":\"errorflow-alert\",\"soc-audit-vm\":\"vm-test-run-soc-audit\"}}"
expect_reject "empty non-VM list" "{\"names\":[$vm_names],\"derivations\":{$vm}}"

exit "$fail"
