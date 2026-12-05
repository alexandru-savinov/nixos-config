#!/usr/bin/env bash
set -euo pipefail
umask 077

gate=${1:-$(dirname -- "$0")/../scripts/ci/review-secret-gate.sh}
gate=$(cd -- "$(dirname -- "$gate")" && pwd)/$(basename -- "$gate")
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

check_gate() {
    local label=$1 expected=$2 expected_status=$3 secret=$4 status=0 offset
    shift 4
    bash "$gate" "$@" >"$tmp/stdout" 2>"$tmp/stderr" || status=$?

    if [[ $expected == found ]]; then
        # Every longer substring contains at least one of these 8-byte windows.
        for ((offset = 0; offset + 8 <= ${#secret}; offset++)); do
            if grep -aFq -- "${secret:offset:8}" "$tmp/stdout" "$tmp/stderr"; then
                fail "$label leaked part of a fixture value"
            fi
        done
    fi
    [[ $status -eq $expected_status ]] || fail "$label returned status $status, expected $expected_status"
    printf '%s\n' "$expected" >"$tmp/expected"
    cmp -s "$tmp/expected" "$tmp/stdout" || fail "$label returned unexpected stdout"
    [[ ! -s $tmp/stderr ]] || fail "$label returned unexpected stderr"
    printf 'ok: %s\n' "$label"
}

export LC_ALL=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
git init -q --template= "$tmp/repo"
cd "$tmp/repo"
git config user.name 'Review gate fixture'
git config user.email 'fixture@example.invalid'
git config gc.auto 0
git commit -qm 'base' --allow-empty
base=$(git rev-parse HEAD)
printf '%s\n' 'ordinary change' > readme.txt
git add readme.txt
git commit -qm 'clean change'
clean_head=$(git rev-parse HEAD)
check_gate 'clean range' clean 0 '' "$base" "$clean_head"

# Assemble synthetic values at runtime. None of the full values belong in this file.
github_value='ghp_''tA7v2Bs9Jk0Lm3Np''6Rx4Uw1Yz8Cq5De2FgHs'
telegram_value='246813579'':'"$(printf 'Ab4_xY7%.0s' 1 2 3 4 5)"
openrouter_value='sk-or-''v1-'"$(printf '6a2d7c4e%.0s' 1 2 3 4 5 6 7 8)"
aws_value='AK''IA''A3J2Q7M5C4N6R5TP'

git checkout -q --detach "$clean_head"
printf '%s\n' "$github_value" > settings.txt
git add settings.txt
git commit -qm 'add fixture value'
check_gate 'value added in one commit' found 1 "$github_value" "$clean_head" "$(git rev-parse HEAD)"
git rm -q settings.txt
git commit -qm 'remove fixture value'
check_gate 'value added and removed in the range' found 1 "$github_value" "$clean_head" "$(git rev-parse HEAD)"

# Mirror the custom shape rules from the secret-scan config in PR #684.
config=$tmp/rules.toml
cat >"$config" <<'TOML'
[extend]
useDefault = true

[[rules]]
id = "telegram-bot-token-shape"
regex = '''(?:^|[^0-9])([0-9]{8,10}:[A-Za-z0-9_-]{35})(?:[^A-Za-z0-9_-]|$)'''
secretGroup = 1
keywords = [":"]

[[rules]]
id = "openrouter-api-key"
regex = '''sk-or-v1-[0-9a-f]{64}'''
keywords = ["sk-or-v1-"]
TOML

check_value() {
    local label=$1 value=$2
    shift 2
    git checkout -q --detach "$clean_head"
    printf '%s\n' "$value" > settings.txt
    git add settings.txt
    git commit -qm 'add shape fixture'
    check_gate "$label" found 1 "$value" "$clean_head" "$(git rev-parse HEAD)" "$@"
}

check_value 'Telegram bot token shape' "$telegram_value" "$config"
check_value 'OpenRouter key shape' "$openrouter_value" "$config"
check_value 'AWS key shape under default rules' "$aws_value"

# A checkout's rule file, ignored fingerprint and inline allow marker cannot
# suppress a match when the trusted config is absent.
git checkout -q --detach "$clean_head"
printf '%s\n' 'invalid = [' > .gitleaks.toml
printf '%s # gitleaks:allow\n' "$aws_value" > settings.txt
git add settings.txt
git commit -qm 'add inline allow fixture'
aws_head=$(git rev-parse HEAD)
printf '%s:settings.txt:aws-access-token:1\n' "$aws_head" > .gitleaksignore
check_gate 'absent config uses defaults and ignores checkout settings' found 1 "$aws_value" \
    "$clean_head" "$aws_head" "$tmp/absent.toml"

check_gate 'invalid base' error 2 '' 'HEAD~1' "$clean_head"
check_gate 'nonexistent base' error 2 '' '0000000000000000000000000000000000000000' "$clean_head"
check_gate 'invalid head' error 2 '' "$base" HEAD
check_gate 'empty range' error 2 '' "$clean_head" "$clean_head"
check_gate 'empty reversed range' error 2 '' "$clean_head" "$base"
check_gate 'invalid config' error 2 '' "$base" "$clean_head" "$PWD/.gitleaks.toml"

cp "$config" "$tmp/unreadable.toml"
chmod 000 "$tmp/unreadable.toml"
if [[ -r $tmp/unreadable.toml ]]; then
    # Root can read mode 000 files. Use an existing link with no readable target.
    rm -- "$tmp/unreadable.toml"
    ln -s "$tmp/missing-target" "$tmp/unreadable.toml"
fi
check_gate 'unreadable config' error 2 '' "$base" "$clean_head" "$tmp/unreadable.toml"

# Break a blob in the disposable repository while leaving the commit IDs valid.
blob=$(git rev-parse "$aws_head:settings.txt")
rm -- ".git/objects/${blob:0:2}/${blob:2}"
check_gate 'Git patch read failure' error 2 '' "$clean_head" "$aws_head"
