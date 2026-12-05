#!/usr/bin/env bash
set -euo pipefail
umask 077

gate=${1:-$(dirname -- "$0")/../scripts/ci/review-secret-gate.sh}
gate=$(cd -- "$(dirname -- "$gate")" && pwd)/$(basename -- "$gate")
policy=${2:-$(dirname -- "$0")/../.gitleaks.toml}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
config=$tmp/policy.toml
cp -- "$policy" "$config"

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

contains_secret_part() {
    local secret=$1 offset
    shift
    # Every longer substring contains at least one of these 8-byte windows.
    for ((offset = 0; offset + 8 <= ${#secret}; offset++)); do
        if grep -aFq -- "${secret:offset:8}" "$@"; then
            return 0
        fi
    done
    return 1
}

check_gate() {
    local label=$1 expected=$2 expected_status=$3 secret=$4 status=0
    shift 4
    TMPDIR="$tmp/gate-tmp" bash "$gate" "$@" >"$tmp/stdout" 2>"$tmp/stderr" || status=$?

    if [[ $expected == found ]] && contains_secret_part "$secret" "$tmp/stdout" "$tmp/stderr"; then
        fail "$label leaked part of a fixture value"
    fi
    [[ $status -eq $expected_status ]] || fail "$label returned status $status, expected $expected_status"
    printf '%s\n' "$expected" >"$tmp/expected"
    cmp -s "$tmp/expected" "$tmp/stdout" || fail "$label returned unexpected stdout"
    [[ ! -s $tmp/stderr ]] || fail "$label returned unexpected stderr"
    [[ -z $(ls -A -- "$tmp/gate-tmp") ]] || fail "$label left temporary files behind"
    printf 'ok: %s\n' "$label"
}

check_found() {
    check_gate "$1" found 1 "$2" "$3" "$(git rev-parse HEAD)" "$config"
}

# The shim runs the real scanner and snapshots finding reports before the gate
# removes them. Only the dedicated redaction checks use it.
mkdir "$tmp/bin" "$tmp/reports" "$tmp/gate-tmp"
FIXTURE_GITLEAKS=$(command -v gitleaks)
export FIXTURE_GITLEAKS
export FIXTURE_REPORT_DIR=$tmp/reports
fixture_bash=$(command -v bash)
printf '#!%s\n' "$fixture_bash" >"$tmp/bin/gitleaks"
cat >>"$tmp/bin/gitleaks" <<'SH'
set -eu
status=0
"$FIXTURE_GITLEAKS" "$@" || status=$?
if [[ $status -eq 10 ]]; then
    for arg in "$@"; do
        case "$arg" in
            --report-path=*) cp -- "${arg#*=}" "$FIXTURE_REPORT_DIR/$1.json" ;;
        esac
    done
fi
exit "$status"
SH
chmod +x "$tmp/bin/gitleaks"

assert_redacted_report() {
    local source=$1 secret=$2 report=$FIXTURE_REPORT_DIR/$1.json
    if [[ ! -s $report ]]; then
        return 2
    fi
    if contains_secret_part "$secret" "$report"; then
        return 1
    fi
}

export LC_ALL=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
git init -q --template= "$tmp/repo"
cd "$tmp/repo"
git config user.name 'Review gate fixture'
git config user.email 'fixture@example.invalid'
git config gc.auto 0
git config diff.renames true
git commit -qm 'base' --allow-empty
base=$(git rev-parse HEAD)
printf '%s\n' 'ordinary change' > readme.txt
git add readme.txt
git commit -qm 'clean change'
clean_head=$(git rev-parse HEAD)
check_gate 'clean range with relative config' clean 0 '' "$base" "$clean_head" ../policy.toml

# Assemble synthetic values at runtime. None of the full values belong in this file.
github_value='ghp_''tA7v2Bs9Jk0Lm3Np''6Rx4Uw1Yz8Cq5De2FgHs'
telegram_value='246813579'':'"$(printf 'Ab4_xY7%.0s' 1 2 3 4 5)"
openrouter_value='sk-or-''v1-'"$(printf '6a2d7c4e%.0s' 1 2 3 4 5 6 7 8)"
newsapi_value=$(printf 'f5d2e9a4%.0s' 1 2 3 4)
aws_value='AK''IA''A3J2Q7M5C4N6R5TP'

printf '%s\n' "$github_value" > settings.txt
git add settings.txt
git commit -qm 'add fixture value'
added_head=$(git rev-parse HEAD)
PATH="$tmp/bin:$PATH" check_found 'value added in one commit' "$github_value" "$clean_head"
for source in git stdin; do
    assert_redacted_report "$source" "$github_value" || fail "$source report is missing or contains an unredacted value"
    printf 'ok: %s report is redacted\n' "$source"
done

rm -- "$FIXTURE_REPORT_DIR/git.json" "$FIXTURE_REPORT_DIR/stdin.json"
sed 's/ --redact=100 / /g' "$gate" >"$tmp/gate-without-redact.sh"
PATH="$tmp/bin:$PATH" gate="$tmp/gate-without-redact.sh" \
    check_found 'redaction mutant still suppresses public output' "$github_value" "$clean_head"
for source in git stdin; do
    status=0
    assert_redacted_report "$source" "$github_value" || status=$?
    [[ $status -eq 1 ]] || fail "removing --redact did not expose a value in the $source report"
    printf 'ok: redaction mutant fails the %s report assertion\n' "$source"
done

git rm -q settings.txt
git commit -qm 'remove fixture value'
removed_head=$(git rev-parse HEAD)
check_found 'value added and removed in the range' "$github_value" "$clean_head"

# These values entered history before the scanned range. They appear in the
# reviewer's diff as a deleted line, context, and a header respectively.
check_found 'deletion of a value present at base' "$github_value" "$added_head"

git checkout -q --detach "$added_head"
printf '%s\n' 'line added next to the fixture value' >>settings.txt
git add settings.txt
git commit -qm 'change next to base value'
check_found 'value present only in diff context' "$github_value" "$added_head"

git checkout -q --detach "$clean_head"
printf '%s\n' 'ordinary content' >"$github_value.txt"
git add -- "$github_value.txt"
git commit -qm 'add a synthetic value to a filename'
check_found 'value present only in diff headers' "$github_value" "$clean_head"

# With rename detection enabled, the reviewer sees only rename headers here.
git checkout -q --detach "$added_head"
git mv settings.txt renamed.txt
git commit -qm 'rename file with a base value'
check_found 'unchanged value in a renamed file' "$github_value" "$added_head"

check_value() {
    local label=$1 value=$2 path=$3 prefix=${4-}
    git checkout -q --detach "$clean_head"
    printf '%s%s\n' "$prefix" "$value" >"$path"
    git add -- "$path"
    git commit -qm 'add shape fixture'
    check_found "$label" "$value" "$clean_head"
}

check_value 'Telegram bot token shape' "$telegram_value" settings.txt
check_value 'OpenRouter key shape' "$openrouter_value" settings.txt
check_value 'NewsAPI key shape' "$newsapi_value" settings.txt 'NEWSAPI_KEY='
check_value 'AWS access key shape' "$aws_value" settings.txt
check_value 'value in package-lock.json' "$github_value" package-lock.json

# The value is gone from the final diff so only history can catch it.
# Neither checkout policy nor native or inline ignores can suppress the match.
git checkout -q --detach "$clean_head"
printf '%s\n' 'invalid = [' > .gitleaks.toml
printf '%s # gitleaks:allow\n' "$aws_value" > settings.txt
git add settings.txt
git commit -qm 'add inline allow fixture'
aws_head=$(git rev-parse HEAD)
printf '%s:settings.txt:aws-access-token:1\n' "$aws_head" > .gitleaksignore
git rm -q settings.txt
git commit -qm 'remove inline allow fixture'
check_found 'checkout policy and ignores do not suppress history findings' "$aws_value" "$clean_head"

check_gate 'invalid base' error 2 '' 'HEAD~1' "$clean_head" "$config"
check_gate 'nonexistent base' error 2 '' '0000000000000000000000000000000000000000' "$clean_head" "$config"
check_gate 'invalid head' error 2 '' "$base" HEAD "$config"
check_gate 'empty range' error 2 '' "$clean_head" "$clean_head" "$config"
check_gate 'empty reversed range' error 2 '' "$clean_head" "$base" "$config"
check_gate 'missing config argument' error 2 '' "$base" "$clean_head"
check_gate 'missing config file' error 2 '' "$base" "$clean_head" "$tmp/absent.toml"
: >"$tmp/empty.toml"
check_gate 'empty config file' error 2 '' "$base" "$clean_head" "$tmp/empty.toml"
check_gate 'invalid config' error 2 '' "$base" "$clean_head" "$PWD/.gitleaks.toml"

cp "$config" "$tmp/unreadable.toml"
chmod 000 "$tmp/unreadable.toml"
if [[ -r $tmp/unreadable.toml ]]; then
    # Root can read mode 000 files. Use an existing link with no readable target.
    rm -- "$tmp/unreadable.toml"
    ln -s "$tmp/missing-target" "$tmp/unreadable.toml"
fi
check_gate 'unreadable config' error 2 '' "$base" "$clean_head" "$tmp/unreadable.toml"

# The blob is needed to read history but absent from both endpoint trees.
blob=$(git rev-parse "$added_head:settings.txt")
object=.git/objects/${blob:0:2}/${blob:2}
chmod u+w "$object"
printf '%s\n' 'corrupt Git object' >"$object"
git diff --no-ext-diff --no-textconv --exit-code "$clean_head...$removed_head" --
check_gate 'corrupt blob in history with a clean rendered diff' error 2 '' "$clean_head" "$removed_head" "$config"
