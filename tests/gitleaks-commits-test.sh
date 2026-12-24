#!/usr/bin/env bash
# Tests for scripts/ci/gitleaks-commits.sh using throwaway repos and invented
# canaries assembled at runtime (no full canary string exists in this repo).
# Needs gitleaks, git, coreutils and python3 (3.11+, for tomllib) on PATH.
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
script=$root/scripts/ci/gitleaks-commits.sh
config=$root/.gitleaks.toml

work=$(mktemp -d) || { echo 'error: could not allocate fixture workspace' >&2; exit 1; }
trap 'find "$work" -xdev -delete' EXIT
mkdir "$work/empty-policy" || exit 1

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
failed_names=()
bad() { fail=$((fail + 1)); failed_names+=("$1"); echo "FAIL - $1"; }

hex64() {
    local out
    out=$(printf '%s' "$1" | { sha256sum 2>/dev/null || shasum -a 256; })
    printf '%s' "${out:0:64}"
}

shapes="telegram telegram_url telegram_dash telegram_min_id openrouter openrouter_bearer hex64
NEWSAPI_KEY NEWS_API_KEY NEWSAPI_API_KEY newsApiKey newsapi_url newsapi_url_later_param
newsapi_bearer newsapi_x_api_key newsapi_authorization newsapi_header_first"

# emit SHAPE -> sets LINE (a source line), VALUE (the secret part), RULE
emit() {
    local h tail id
    h=$(hex64 "seed-$1")
    id=$(printf '%s' 4815162342)
    tail=$(printf '%s' "${h:0:35}" | tr 'a-f0-9' 'k-pQ-Z')
    case "$1" in
    telegram)
        VALUE="$id:$tail"
        LINE="BOT_TOKEN=$VALUE"
        RULE=telegram-bot-token-shape
        ;;
    telegram_url)
        VALUE="$id:$tail"
        LINE="url: https://api.example.invalid/bot$VALUE/getMe"
        RULE=telegram-bot-token-shape
        ;;
    telegram_dash)
        VALUE="$id:${tail:0:34}-"
        LINE="BOT_TOKEN=$VALUE"
        RULE=telegram-bot-token-shape
        ;;
    telegram_min_id)
        VALUE="${id:0:8}:$tail"
        LINE="BOT_TOKEN=\"$VALUE\""
        RULE=telegram-bot-token-shape
        ;;
    openrouter)
        VALUE="sk-or-v1-$h"
        LINE="OPENROUTER_KEY=$VALUE"
        RULE=openrouter-api-key
        ;;
    openrouter_bearer)
        VALUE="sk-or-v1-$h"
        LINE="{\"Authorization\": \"Bearer $VALUE\"}"
        RULE=openrouter-api-key
        ;;
    hex64)
        VALUE=$h
        LINE="api_key = \"$VALUE\""
        RULE=bare-hex64-key
        ;;
    NEWSAPI_KEY|NEWS_API_KEY|NEWSAPI_API_KEY)
        VALUE=${h:0:32}
        LINE="$1=\"$VALUE\""
        RULE=newsapi-api-key
        ;;
    newsApiKey)
        VALUE=${h:0:32}
        LINE="{\"$1\": \"$VALUE\"}"
        RULE=newsapi-api-key
        ;;
    newsapi_url)
        VALUE=${h:0:32}
        LINE="https://newsapi.org/v2/everything?apiKey=$VALUE&q=test"
        RULE=newsapi-api-key
        ;;
    newsapi_url_later_param)
        VALUE=${h:0:32}
        LINE="https://newsapi.org/v2/everything?q=test&apiKey=$VALUE"
        RULE=newsapi-api-key
        ;;
    newsapi_bearer|newsapi_x_api_key|newsapi_authorization|newsapi_header_first)
        VALUE=${h:0:32}
        case "$1" in
            newsapi_bearer) LINE=$'GET https://newsapi.org/v2/everything\n'"Authorization: Bearer $VALUE" ;;
            newsapi_x_api_key) LINE="news-api headers: {\"X-Api-Key\": \"$VALUE\"}" ;;
            newsapi_authorization) LINE="https://newsapi.org/v2/sources Authorization: $VALUE" ;;
            newsapi_header_first) LINE="curl -H 'Authorization: Bearer $VALUE' https://newsapi.org/v2/sources" ;;
        esac
        RULE=newsapi-api-key
        ;;
    esac
}

newrepo() {
    local d
    d=$(mktemp -d "$work/repo.XXXXXX") || {
        echo 'error: could not allocate fixture repository' >&2
        return 1
    }
    git -C "$d" init -q -b main
    printf 'hello\n' >"$d/README"
    git -C "$d" add -A
    git -C "$d" commit -q -m base
    printf '%s' "$d"
}

# scan SCRIPT REPO BASE HEAD [TRUSTED_DIR [CONFIG]] -> status; output in $work/out
scan() {
    (cd "$2" && "$BASH" "$1" "$3" "$4" "${6:-$config}" "${5:-$work/empty-policy}") >"$work/out" 2>&1
}

file_id() {
    local hash
    hash=$(hex64 "$1")
    printf 'sha256:%s' "${hash:0:16}"
}

# expect_caught LABEL RULE VALUE RC: the last scan must have exited 1 with RULE
# named in its output, and the output may carry neither the value nor the
# commit message sentinel.
expect_caught() {
    local label=$1 rule=$2 value=$3 rc=$4 good=1
    [ "$rc" -eq 1 ] || good=0
    grep -q "finding: rule=$rule " "$work/out" || good=0
    if grep -qF -- "$value" "$work/out"; then good=0; fi
    if grep -qF -- "msg-sentinel" "$work/out"; then good=0; fi
    if [ "$good" -eq 1 ]; then ok "$label (exit 1, rule $rule, redacted)"; else bad "$label (exit $rc, rule $rule)"; fi
}

add_then_remove() {
    printf '%s\n' "$LINE" >"$1/app.conf"
    git -C "$1" add -A
    git -C "$1" commit -q -m "msg-sentinel add"
    git -C "$1" rm -q app.conf
    git -C "$1" commit -q -m remove
}

# merge repo: canary exists only in the merge commit
make_merge_repo() {
    git -C "$1" checkout -q -b side
    printf 's\n' >"$1/side.txt"
    git -C "$1" add -A && git -C "$1" commit -q -m side
    git -C "$1" checkout -q main
    printf 'm\n' >"$1/main.txt"
    git -C "$1" add -A && git -C "$1" commit -q -m mainline
    git -C "$1" merge -q --no-ff --no-commit side >/dev/null 2>&1
    printf '%s\n' "$LINE" >"$1/evil.conf"
    git -C "$1" add -A
    git -C "$1" commit -q -m merge
}

# all_exit SCRIPT CODE: 0 if every shape ends with exactly exit CODE
all_exit() {
    local sc=$1 s r b
    for s in $shapes; do
        emit "$s"
        r=$(newrepo) || exit 1
        b=$(git -C "$r" rev-parse HEAD)
        add_then_remove "$r"
        scan "$sc" "$r" "$b" HEAD
        [ "$?" -eq "$2" ] || return 1
    done
}

merge_exit() {
    local r b
    emit openrouter
    r=$(newrepo) || exit 1
    b=$(git -C "$r" rev-parse HEAD)
    make_merge_repo "$r"
    scan "$1" "$r" "$b" HEAD
    [ "$?" -eq "$2" ]
}

echo "== (a) add then remove inside the range"
for s in $shapes; do
    emit "$s"
    r=$(newrepo) || exit 1
    b=$(git -C "$r" rev-parse HEAD)
    add_then_remove "$r"
    scan "$script" "$r" "$b" HEAD
    expect_caught "a/$s" "$RULE" "$VALUE" $?
done

echo "== (f) scan paths dropped by the upstream global allowlist"
emit openrouter
for path in package-lock.json .gitleaks.toml; do
    r=$(newrepo) || exit 1
    b=$(git -C "$r" rev-parse HEAD)
    printf '%s\n' "$LINE" >"$r/$path"
    git -C "$r" add -A && git -C "$r" commit -q -m formerly-excluded
    scan "$script" "$r" "$b" HEAD
    rc=$?
    if grep -Fq "file=$(file_id "$path") line=1" "$work/out"; then
        expect_caught "f/$path" "$RULE" "$VALUE" "$rc"
    else bad "f/$path missing from findings (exit $rc)"; fi
done

echo "== round 2: relative config, path redaction and vendored exclusions"
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
# The Nix check copies the config from the read-only store: write a fresh file.
cat "$config" >"$r/.gitleaks.toml"
printf '\n# %s\n' "$LINE" >>"$r/.gitleaks.toml"
git -C "$r" add -A && git -C "$r" commit -q -m relative-config
scan "$script" "$r" "$b" HEAD "$work/empty-policy" .gitleaks.toml
expect_caught "r2/#2 relative .gitleaks.toml is scanned" "$RULE" "$VALUE" $?

r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
path="sample.$VALUE"
printf '%s\n' "$LINE" >"$r/$path"
git -C "$r" add -A && git -C "$r" commit -q -m private-path
scan "$script" "$r" "$b" HEAD
rc=$?
if grep -Fq -- "$VALUE" "$work/out"; then
    bad "r2/#5 filename canary printed in findings (exit $rc)"
elif grep -Fq "file=$(file_id "$path") line=1" "$work/out"; then
    expect_caught "r2/#5 finding exposes only the file ID" "$RULE" "$VALUE" "$rc"
else bad "r2/#5 file ID missing (exit $rc)"; fi

policy=$work/path-policy
mkdir "$policy"
fp="$path:$RULE:sha256=$(hex64 "$VALUE")"
printf '%s\n' "$fp" >"$policy/.gitleaksignore"
printf -- '- 2026-01-02 `%s` reviewed fixture\n' "$fp" >"$policy/SECRETS-ROTATION.md"
GITHUB_STEP_SUMMARY=$work/path-summary scan "$script" "$r" "$b" HEAD "$policy"
rc=$?
if [ "$rc" -eq 0 ] && grep -Fq 'exceptions active: 1' "$work/out" \
    && [ -s "$work/path-summary" ] && ! grep -Fq -- "$VALUE" "$work/out" "$work/path-summary"; then
    ok "r2/#5 raw path applies in private and stays out of the summary"
else bad "r2/#5 path exception failed or disclosed the filename (exit $rc)"; fi

for kind in pat app; do
    case "$kind" in
    pat) prefix=ghp_; rule=github-pat ;;
    app) prefix=ghs_; rule=github-app-token ;;
    esac
    hash=$(hex64 "synthetic-github-$kind")
    value="$prefix${hash:0:36}"
    r=$(newrepo) || exit 1
    b=$(git -C "$r" rev-parse HEAD)
    mkdir -p "$r/vendor/@octokit/auth-token"
    printf '%s\n' "$value" >"$r/vendor/@octokit/auth-token/README.md"
    git -C "$r" add -A && git -C "$r" commit -q -m vendored-path
    scan "$script" "$r" "$b" HEAD
    expect_caught "r2/#6 $rule in the formerly excluded README" "$rule" "$value" $?
done

echo "== (g) repository diff attributes cannot hide a value"
for attr in '* -diff' '* binary'; do
    emit openrouter
    r=$(newrepo) || exit 1
    b=$(git -C "$r" rev-parse HEAD)
    printf '%s\n' "$attr" >"$r/.gitattributes"
    printf '%s\n' "$LINE" >"$r/app.conf"
    git -C "$r" add -A && git -C "$r" commit -q -m attrs
    scan "$script" "$r" "$b" HEAD
    expect_caught "g/attributes '$attr'" "$RULE" "$VALUE" $?
done

echo "== (h) inline allow comment does not suppress"
emit hex64
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
printf '%s # gitleaks:allow\n' "$LINE" >"$r/app.conf"
git -C "$r" add -A && git -C "$r" commit -q -m allow
scan "$script" "$r" "$b" HEAD
expect_caught "h/inline allow" "$RULE" "$VALUE" $?

echo "== (m) value introduced only in a merge commit"
emit openrouter
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
make_merge_repo "$r"
scan "$script" "$r" "$b" HEAD
expect_caught "m/merge-only" "$RULE" "$VALUE" $?

# update repo: the value lands on main; a feature branch is then updated from
# main by a merge. The PR range is main..feature, so the value itself is outside
# it and only the merge commit is scanned. $2: extra content added in the merge.
make_update_repo() {
    git -C "$1" checkout -q -b feature
    printf 'f\n' >"$1/feature.txt"
    git -C "$1" add -A && git -C "$1" commit -q -m feature
    git -C "$1" checkout -q main
    printf '%s\n' "$LINE" >"$1/main.conf"
    git -C "$1" add -A && git -C "$1" commit -q -m "msg-sentinel main"
    git -C "$1" checkout -q feature
    git -C "$1" merge -q --no-ff --no-commit main >/dev/null 2>&1
    if [ -n "${2:-}" ]; then
        printf '%s\n' "$2" >"$1/planted.conf"
        git -C "$1" add -A
    fi
    git -C "$1" commit -q -m update
    # A fast-forward or a failed merge would leave nothing for the cases to test.
    if [ "$(git -C "$1" rev-list --count --min-parents=2 main..feature)" -ne 1 ]; then
        echo "error: the update fixture has no merge commit in main..feature" >&2
        return 1
    fi
}

echo "== (u) a clean update merge from main is not a new value"
emit openrouter
r=$(newrepo) || exit 1
made=0; make_update_repo "$r" || made=$?
scan "$script" "$r" main feature
rc=$?
if [ "$made" -ne 0 ]; then bad "u/update fixture"
elif [ "$rc" -eq 0 ] && ! grep -q "finding:" "$work/out"; then ok "u/clean update merge scans green"; else bad "u/clean update merge (exit $rc)"; fi

echo "== (v) a value planted in an update merge is caught"
emit openrouter
r=$(newrepo) || exit 1
planted=$LINE
emit telegram
made=0; make_update_repo "$r" "$planted" || made=$?
emit openrouter
scan "$script" "$r" main feature
rc=$?
if [ "$made" -ne 0 ]; then bad "v/update fixture"
else expect_caught "v/value planted in the update merge" "$RULE" "$VALUE" "$rc"; fi

# conflict repo: feature and main both change the same line of shared.conf, and
# main is merged into feature with a conflict. $2: what the resolution writes to
# shared.conf. $3 (optional): a line committed earlier on feature in older.conf.
make_conflict_repo() {
    printf 'base\n' >"$1/shared.conf"
    git -C "$1" add -A && git -C "$1" commit -q -m shared
    git -C "$1" checkout -q -b feature
    if [ -n "${3:-}" ]; then
        printf '%s\n' "$3" >"$1/older.conf"
        git -C "$1" add -A && git -C "$1" commit -q -m "msg-sentinel older"
    fi
    printf 'feature side\n' >"$1/shared.conf"
    git -C "$1" add -A && git -C "$1" commit -q -m feature
    git -C "$1" checkout -q main
    printf 'main side\n' >"$1/shared.conf"
    git -C "$1" add -A && git -C "$1" commit -q -m mainline
    git -C "$1" checkout -q feature
    if git -C "$1" merge -q --no-ff --no-commit main >/dev/null 2>&1; then
        echo "error: the conflict fixture merged cleanly" >&2
        return 1
    fi
    printf '%s\n' "$2" >"$1/shared.conf"
    git -C "$1" add -A
    git -C "$1" commit -q -m "msg-sentinel resolve"
}

echo "== (c) a value planted in a conflict resolution is caught"
emit openrouter
r=$(newrepo) || exit 1
if make_conflict_repo "$r" "$LINE"; then
    scan "$script" "$r" main feature
    rc=$?
    expect_caught "c/value planted in a conflict resolution" "$RULE" "$VALUE" "$rc"
    # In the remerge view Gitleaks names a conflicted file "b/<path>" (a
    # "remerge CONFLICT (...)" line ends the diff header and the name comes from
    # "diff --git"); the conflicted-file pass names it "<path>". The scanner maps
    # the "b/" name back to the conflicted path of that merge, so the finding,
    # its key and any exception use "shared.conf", and it is reported once.
    if grep -Fq "file=$(file_id shared.conf) " "$work/out" && ! grep -Fq "file=$(file_id b/shared.conf) " "$work/out"; then
        ok "c/finding names shared.conf (normalised key)"
    else bad "c/finding is not normalised to shared.conf"; fi
    if [ "$(grep -c "finding:" "$work/out")" -eq 1 ]; then ok "c/reported once"; else bad "c/reported $(grep -c "finding:" "$work/out") times"; fi
else bad "c/conflict fixture"; fi

echo "== (c2) the scan continues past a conflicted merge"
emit openrouter
r=$(newrepo) || exit 1
if make_conflict_repo "$r" "resolved text" "$LINE"; then
    scan "$script" "$r" main feature
    rc=$?
    expect_caught "c2/value in an older commit after a conflicted merge" "$RULE" "$VALUE" "$rc"
    if grep -Fq "file=$(file_id older.conf) " "$work/out"; then ok "c2/finding names older.conf"; else bad "c2/finding does not name older.conf"; fi
else bad "c2/conflict fixture"; fi

# A rule whose own path regex is anchored at the start does not match the name
# "b/<path>" of the remerge view. The passes against the parents use the real
# name, so the rule still fires there and needs no b/-tolerant form (#770).
# make_anchored_config FILE: CONFIG plus such a rule for shared.conf.
make_anchored_config() {
    cat "$config" - >"$1" <<'TOML'

[[rules]]
id = "anchored-path"
path = '''^shared\.conf$'''
regex = '''anchored-canary-[0-9]{6}'''
TOML
}

echo "== (c3) a rule with a start-anchored path fires on a conflicted file"
make_anchored_config "$work/anchored.toml"
anchored_value="anchored-canary-$(printf '%s' 481516)"
r=$(newrepo) || exit 1
if make_conflict_repo "$r" "$anchored_value"; then
    scan "$script" "$r" main feature "$work/empty-policy" "$work/anchored.toml"
    expect_caught "c3/start-anchored path rule" anchored-path "$anchored_value" $?
else bad "c3/conflict fixture"; fi

# Path allowlists and the b/ prefix: a conflicted remerge names a file
# "b/<path>" (see (c)), so a path regex that matches "b/X" but not "X" would
# allowlist a root path X there. For every paths/path regex in CONFIG,
# match("b/"+X) must imply match(X). Two checks, both on the regexes of a real
# TOML parse: a sample of paths (PCRE approximates Go RE2 for these patterns),
# and the regex text itself, because samples only show what they contain.
# path_regexes CFG: every paths/path regex, one per line; fails when the file
# does not parse or extends another config, whose regexes are not visible here.
# Gitleaks reads keys without regard to case.
path_regexes() {
    python3 -I - "$1" <<'PY'
import sys
import tomllib


def walk(node):
    if isinstance(node, list):
        for item in node:
            yield from walk(item)
    elif isinstance(node, dict):
        for key, value in node.items():
            if key.lower() == "path":
                yield value
            elif key.lower() == "paths":
                yield from value
            else:
                yield from walk(value)


with open(sys.argv[1], "rb") as f:
    config = tomllib.load(f)
if "extend" in map(str.lower, config):
    sys.exit("error: [extend] adds path regexes this check cannot see")
found = list(walk(config))
if any("\n" in regex for regex in found):
    sys.exit("error: a path regex spans lines")
for regex in found:
    print(regex)
PY
}
# safe_form RE: true when the text of RE proves the rule above for every X.
# Accepted: an optional (?i); an optional start "^" or "(?:^|/)"; an optional
# "[^/]+"; then one required literal other than "b" and "/"; then anything
# without a top-level "|" or a special group. Such a match cannot use the added
# "b/": the literal is neither of its characters, "[^/]+" cannot cross the "/",
# and a "/" matched by "(?:^|/)" becomes the start of X. Anything else is
# reported, even if harmless: rewrite the regex or extend the proof.
safe_form() {
    local head tail
    head='(\(\?i\))?(\^|\((\?:)?\^\|\\?/\))?(\[\^\\?/\]\+)?(\\\.|[ac-zAC-Z0-9_])(?![?*{])'
    tail='(?<atom>[^\\()\[|]|\\[^Q]|\[\^?\]?([^\]\\]|\\[^Q])*\]|\((\?:|(?!\?))((?&atom)|\|)*\))*'
    printf '%s\n' "$1" | grep -qP -- "^$head$tail\$"
}
# rx_match RE STRING: 0 match, 1 no match; a matcher error (exit > 1) prints an
# error line, which the callers treat as a failure.
rx_match() {
    local rc=0
    printf '%s\n' "$2" | grep -qP -- "$1" || rc=$?
    if [ "$rc" -gt 1 ]; then echo "error: grep -P exited $rc on /$1/" >&2; echo "matcher-error: $1"; return 2; fi
    return "$rc"
}
# b_prefix_violations CFG: one line per violation, unproven regex, matcher error
# or parse error; empty means none.
b_prefix_violations() {
    local cfg=$1 regexes re x rb rx
    local samples=(vendor/x.go README docs/a.md app.conf tests/fixtures/f.json a.bb x.inc
        main.tf infra/a.hcl ci.yml .github/workflows/check.yml nuget.config cert.p12 sub/cert.pfx
        index.php go.sum package-lock.json node_modules/m/i.js shared.conf)
    if ! regexes=$(path_regexes "$cfg"); then echo "parse-error: $cfg"; return; fi
    [ -n "$regexes" ] || return 0
    while IFS= read -r re; do
        safe_form "$re" || echo "unproven: $re"
        for x in "${samples[@]}"; do
            rb=0; rx_match "$re" "b/$x" || rb=$?
            rx=0; rx_match "$re" "$x" || rx=$?
            if [ "$rb" -eq 0 ] && [ "$rx" -eq 1 ]; then echo "violation: $re matches b/$x but not $x"; fi
        done
    done <<<"$regexes"
}
# reports CFG GREP_ARGS...: true when the check's output for CFG matches. The
# output is captured first: grep -q on a pipe can end the writer early.
reports() {
    local out
    out=$(b_prefix_violations "$1" 2>/dev/null)
    shift
    grep "$@" <<<"$out"
}
# plant_paths FILE REST: CONFIG plus one rule with the TOML text REST appended.
plant_paths() {
    { cat "$config"; printf "\n[[rules]]\nid = 'planted'\nregex = 'planted-never-matches'\n%s\n" "$2"; } >"$1"
}

echo "== (p2) path allowlists cannot be widened by the b/ prefix"
plant_paths "$work/planted.toml" "[[rules.allowlists]]
paths = [
    '''^b/vendor/''',
]"
if real_regexes=$(path_regexes "$config") && [ -n "$real_regexes" ]; then ok "p2/path regexes are read from the config ($(wc -l <<<"$real_regexes"))"; else bad "p2/no path regex read from the config"; fi
if reports "$work/planted.toml" -q "^violation: \^b/vendor/ "; then ok "p2/a planted ^b/vendor/ allowlist is flagged"; else bad "p2/a planted ^b/vendor/ allowlist was not flagged"; fi

# Every way TOML can write a path regex must reach the check, not only the
# ones the current file uses.
plant_paths "$work/forms.toml" "path = \"^b/basic/\"
allowlists = [ { paths = ['^b/inline/', \"^b/inline2/\"] } ]
[[rules]]
id = 'planted2'
regex = 'planted-never-matches'
\"Path\" = '^b/quoted-key/'
[[rules.allowlists]]
paths = [
    '''^b/[]x]/''', # ] in a class and in a comment
    '^b/after-bracket/',
]"
want=$(printf '%s\n' "$real_regexes" '^b/basic/' '^b/inline/' '^b/inline2/' '^b/quoted-key/' '^b/[]x]/' '^b/after-bracket/')
if [ "$(path_regexes "$work/forms.toml")" = "$want" ]; then ok "p2/every TOML form of a path regex is read"; else bad "p2/a TOML form of a path regex is missed"; fi
printf 'paths = [\n' >"$work/broken.toml"
if reports "$work/broken.toml" -q '^parse-error: '; then ok "p2/an unreadable config is an error"; else bad "p2/an unreadable config passes"; fi
printf '[extend]\nuseDefault = true\n' >"$work/extend.toml"
if reports "$work/extend.toml" -q '^parse-error: '; then ok "p2/an extended config is an error"; else bad "p2/an extended config passes"; fi

# No sample starts with secrets/, so only the regex text can show this one.
plant_paths "$work/unsampled.toml" "path = '^b/secrets/'"
if [ "$(b_prefix_violations "$work/unsampled.toml")" = 'unproven: ^b/secrets/' ]; then ok "p2/a path outside the samples is flagged"; else bad "p2/a path outside the samples is not flagged"; fi
for re in 'b/x' '/x/' 'a?b/x' '^a*b/x' '^../x' '^[a-z]/x' '(?:^|/)b/x' 'x|^b/y' '(?:x|^b/y)' '(?<=b/)x' '\bx' '^(?:b/)?x' '[^/]+/x' '\Qx\E|^b/y' 'x(?i)' ''; do
    if safe_form "$re"; then bad "p2/unsafe form accepted: $re"; else ok "p2/unproven form refused: $re"; fi
done
for re in '^vendor/' '(^|/)x/(?:a|b)$' '[^/]+\.p12$' '^shared\.conf$' '\.[jt]sx?$'; do
    if safe_form "$re"; then ok "p2/safe form accepted: $re"; else bad "p2/safe form refused: $re"; fi
done

rx_match '(' x >/dev/null 2>&1; [ "$?" -eq 2 ] && ok "p2/a matcher error is not read as no match" || bad "p2/a matcher error is read as no match"
plant_paths "$work/matcher.toml" "path = '''('''"
if reports "$work/matcher.toml" -qFx 'matcher-error: ('; then ok "p2/a matcher error in a config is reported"; else bad "p2/a matcher error in a config is not reported"; fi
real=$(b_prefix_violations "$config")
if [ -z "$real" ]; then ok "p2/no path allowlist in .gitleaks.toml matches b/X without X"; else bad "p2/path allowlist widened by b/, unproven or unreadable: $real"; fi

# shape repo: a feature branch with a value in an older commit (older.conf),
# then main is merged in with a conflict of shape $2, resolved by keeping the
# feature side, and the same merge adds zlater.conf with $3. Header-only remerge
# entries (no ---/+++ pair) must not hide later files or older commits.
make_shape_repo() {
    local d=$1 shape=$2 value=$3
    case $shape in
    modify-delete) printf 'base\n' >"$d/gone.conf" ;;
    rename-delete) printf 'base\nmore\nlines\n' >"$d/r.conf" ;;
    file-dir) : ;;
    esac
    git -C "$d" add -A && git -C "$d" commit -q --allow-empty -m shape-base
    git -C "$d" checkout -q -b feature
    printf '%s\n' "$value" >"$d/older.conf"
    git -C "$d" add -A && git -C "$d" commit -q -m "msg-sentinel older"
    case $shape in
    modify-delete) printf 'feature edit\n' >"$d/gone.conf" ;;
    rename-delete) git -C "$d" mv r.conf r2.conf ;;
    file-dir) printf 'file\n' >"$d/fd" ;;
    esac
    git -C "$d" add -A && git -C "$d" commit -q -m feature-side
    git -C "$d" checkout -q main
    case $shape in
    modify-delete) git -C "$d" rm -q gone.conf ;;
    rename-delete) git -C "$d" rm -q r.conf ;;
    file-dir) mkdir "$d/fd" && printf 'dir\n' >"$d/fd/x" && git -C "$d" add -A ;;
    esac
    git -C "$d" commit -q -m main-side
    git -C "$d" checkout -q feature
    if git -C "$d" merge -q --no-ff --no-commit main >/dev/null 2>&1; then
        echo "error: the $shape fixture merged cleanly" >&2
        return 1
    fi
    git -C "$d" add -A
    printf '%s\n' "$value" >"$d/zlater.conf"
    git -C "$d" add -A
    git -C "$d" commit -q -m "msg-sentinel resolve"
    git -C "$d" rev-list --min-parents=2 main..feature | grep -q . || { echo "error: no merge in $shape" >&2; return 1; }
}

echo "== (h) header-only conflict entries do not hide later files or older commits"
for shape in modify-delete rename-delete file-dir; do
    emit openrouter
    r=$(newrepo) || exit 1
    if make_shape_repo "$r" "$shape" "$LINE"; then
        scan "$script" "$r" main feature
        rc=$?
        expect_caught "h/$shape: caught" "$RULE" "$VALUE" "$rc"
        for f in zlater.conf older.conf; do
            if grep -Fq "file=$(file_id "$f") " "$work/out"; then ok "h/$shape: $f scanned"; else bad "h/$shape: $f not scanned"; fi
        done
    else bad "h/$shape fixture"; fi
done

# restore repo (review P1): the value is in the base, main removes it, a feature
# branch from before the removal edits an adjacent line, and a merge with main as
# the FIRST parent resolves the conflict by keeping the value. The value comes back
# to main through that merge and must be reported.
echo "== (r) a value restored by a conflict resolution is caught"
emit openrouter
r=$(newrepo) || exit 1
printf '%s\nline2\n' "$LINE" >"$r/tok.conf"
git -C "$r" add -A && git -C "$r" commit -q -m "msg-sentinel base"
git -C "$r" checkout -q -b old
printf '%s\nline2 old side\n' "$LINE" >"$r/tok.conf"
git -C "$r" add -A && git -C "$r" commit -q -m old-side
git -C "$r" checkout -q main
printf 'line2 main side\n' >"$r/tok.conf"
git -C "$r" add -A && git -C "$r" commit -q -m remove
git -C "$r" checkout -q -b restore
if git -C "$r" merge -q --no-ff --no-commit old >/dev/null 2>&1; then
    bad "r/fixture merged cleanly"
else
    printf '%s\nline2 main side\n' "$LINE" >"$r/tok.conf"
    git -C "$r" add -A && git -C "$r" commit -q -m "msg-sentinel restore"
    scan "$script" "$r" main restore
    expect_caught "r/value restored by a conflict resolution" "$RULE" "$VALUE" $?
fi

# restore-by-shape repo: the value is in s.conf on the base; main deletes the
# file; an `old` branch from before the deletion edits (or renames) it; a
# `restore` branch off main merges `old` with main as the FIRST parent and keeps
# old's file. The remerge view has a header-only entry for it, so the value must
# come from the conflicted-file pass.
make_restore_shape() {
    local d=$1 shape=$2
    printf 'keep\n%s\nmore\n' "$LINE" >"$d/s.conf"
    git -C "$d" add -A && git -C "$d" commit -q -m "msg-sentinel base"
    git -C "$d" checkout -q -b old
    case $shape in
    modify-delete) printf 'keep old\n%s\nmore\n' "$LINE" >"$d/s.conf" ;;
    rename-delete) git -C "$d" mv s.conf s2.conf ;;
    esac
    git -C "$d" add -A && git -C "$d" commit -q -m old-side
    git -C "$d" checkout -q main
    git -C "$d" rm -q s.conf && git -C "$d" commit -q -m remove
    git -C "$d" checkout -q -b restore
    if git -C "$d" merge -q --no-ff --no-commit old >/dev/null 2>&1; then
        echo "error: the $shape restore merged cleanly" >&2
        return 1
    fi
    git -C "$d" add -A && git -C "$d" commit -q -m "msg-sentinel restore"
}
for shape in modify-delete rename-delete; do
    echo "== (r-$shape) a value restored through a $shape conflict is caught"
    emit openrouter
    r=$(newrepo) || exit 1
    if make_restore_shape "$r" "$shape"; then
        scan "$script" "$r" main restore
        expect_caught "r-$shape/value restored through a header-only conflict" "$RULE" "$VALUE" $?
    else bad "r-$shape/fixture"; fi
done

echo "== (r-diff3) a base line restored under conflictStyle=diff3 is caught"
emit openrouter
r=$(newrepo) || exit 1
git -C "$r" config merge.conflictStyle diff3
printf 'top\n%s\nbottom\n' "$LINE" >"$r/t.conf"
git -C "$r" add -A && git -C "$r" commit -q -m "msg-sentinel base"
git -C "$r" checkout -q -b old
printf 'top old\nbottom\n' >"$r/t.conf"
git -C "$r" add -A && git -C "$r" commit -q -m old-side
git -C "$r" checkout -q main
printf 'top main\nbottom\n' >"$r/t.conf"
git -C "$r" add -A && git -C "$r" commit -q -m remove
git -C "$r" checkout -q -b restore
if git -C "$r" merge -q --no-ff --no-commit old >/dev/null 2>&1; then
    bad "r-diff3/fixture merged cleanly"
else
    printf 'top main\n%s\nbottom\n' "$LINE" >"$r/t.conf"
    git -C "$r" add -A && git -C "$r" commit -q -m "msg-sentinel restore"
    scan "$script" "$r" main restore
    expect_caught "r-diff3/base line restored by the resolution" "$RULE" "$VALUE" $?
fi

# guard repo: an update merge from main conflicts in a.conf, while main also
# gained a value in the clean file b.conf. Only conflicted files get the
# first-parent pass, so b.conf (main's own content) must not be reported.
make_guard_repo() {
    local d=$1
    printf 'base\n' >"$d/a.conf"
    git -C "$d" add -A && git -C "$d" commit -q -m guard-base
    git -C "$d" checkout -q -b feature
    printf 'feature side\n' >"$d/a.conf"
    git -C "$d" add -A && git -C "$d" commit -q -m feature
    git -C "$d" checkout -q main
    printf 'main side\n' >"$d/a.conf"
    printf '%s\n' "$LINE" >"$d/b.conf"
    git -C "$d" add -A && git -C "$d" commit -q -m "msg-sentinel main"
    git -C "$d" checkout -q feature
    if git -C "$d" merge -q --no-ff --no-commit main >/dev/null 2>&1; then
        echo "error: the guard fixture merged cleanly" >&2
        return 1
    fi
    printf 'resolved\n' >"$d/a.conf"
    git -C "$d" add -A && git -C "$d" commit -q -m update
}
echo "== (g) an update merge with a conflict elsewhere does not re-report main's values"
emit openrouter
r=$(newrepo) || exit 1
if make_guard_repo "$r"; then
    scan "$script" "$r" main feature
    rc=$?
    if [ "$rc" -eq 0 ] && ! grep -q "finding:" "$work/out"; then ok "g/conflicting update merge scans green"; else bad "g/conflicting update merge (exit $rc)"; fi
else bad "g/fixture"; fi

# A git shim for the fail-closed cases: it changes only `git merge-tree`.
shim=$work/shim-bin
mkdir -p "$shim"
real_git=$(command -v git)
make_shim() { # MODE: fail (exit 128) or clean (print a tree id, exit 0)
    {
        printf '#!%s\n' "$BASH"
        printf 'if [ "${1:-}" = merge-tree ]; then\n'
        if [ "$1" = fail ]; then printf '    exit 128\n'; else printf '    printf "%%s\\0" 4b825dc642cb6eb9a060e54bf8d69288fbee4904; exit 0\n'; fi
        printf 'fi\nexec %s "$@"\n' "$real_git"
    } >"$shim/git"
    chmod +x "$shim/git"
}
echo "== (z) the conflicted-file pass fails closed"
emit openrouter
r=$(newrepo) || exit 1
make_conflict_repo "$r" "resolved text" >/dev/null 2>&1
make_shim fail
(cd "$r" && PATH="$shim:$PATH" "$BASH" "$script" main feature "$config" "$work/empty-policy") >"$work/out" 2>&1
rc=$?
if [ "$rc" -eq 2 ] && grep -q "merge-tree failed" "$work/out"; then ok "z/a failing merge-tree stops the scan"; else bad "z/a failing merge-tree (exit $rc)"; fi
make_shim clean
(cd "$r" && PATH="$shim:$PATH" "$BASH" "$script" main feature "$config" "$work/empty-policy") >"$work/out" 2>&1
rc=$?
if [ "$rc" -eq 2 ] && grep -q "conflict but no conflicted files" "$work/out"; then ok "z/a conflicted merge with an empty file list stops the scan"; else bad "z/empty conflicted list (exit $rc)"; fi
emit openrouter
r=$(newrepo) || exit 1
printf 'base\n' >"$r/x y.conf"
git -C "$r" add -A && git -C "$r" commit -q -m spaced
git -C "$r" checkout -q -b feature
printf 'feature\n' >"$r/x y.conf"; git -C "$r" add -A && git -C "$r" commit -q -m f
git -C "$r" checkout -q main
printf 'main\n' >"$r/x y.conf"; git -C "$r" add -A && git -C "$r" commit -q -m m
git -C "$r" checkout -q feature
git -C "$r" merge -q --no-ff --no-commit main >/dev/null 2>&1
printf 'resolved\n' >"$r/x y.conf"; git -C "$r" add -A && git -C "$r" commit -q -m update
scan "$script" "$r" main feature
rc=$?
if [ "$rc" -eq 2 ] && grep -q "unsafe conflicted file name" "$work/out"; then ok "z/an unsafe conflicted file name stops the scan"; else bad "z/unsafe conflicted name (exit $rc)"; fi

echo "== (r-mirror) a value kept by the first parent through a conflict is caught"
# (r) with the parents swapped: the value is in the base, main removes it and
# edits the next line, the feature branch edits that line too, then merges main
# (feature first) and keeps its own side, value included. The value is
# unchanged against the first parent, so only the second parent shows it.
emit openrouter
r=$(newrepo) || exit 1
printf '%s\nline2\n' "$LINE" >"$r/tok.conf"
git -C "$r" add -A && git -C "$r" commit -q -m "msg-sentinel base"
git -C "$r" checkout -q -b feature
printf '%s\nline2 feature\n' "$LINE" >"$r/tok.conf"
git -C "$r" add -A && git -C "$r" commit -q -m feature-side
git -C "$r" checkout -q main
printf 'line2 main\n' >"$r/tok.conf"
git -C "$r" add -A && git -C "$r" commit -q -m remove
git -C "$r" checkout -q feature
if git -C "$r" merge -q --no-ff --no-commit main >/dev/null 2>&1; then
    bad "r-mirror/fixture merged cleanly"
else
    printf '%s\nline2 feature\n' "$LINE" >"$r/tok.conf"
    git -C "$r" add -A && git -C "$r" commit -q -m "msg-sentinel update"
    scan "$script" "$r" main feature
    expect_caught "r-mirror/value kept by the first parent through a conflict" "$RULE" "$VALUE" $?
fi

# clean re-add repo: the value is in clean.conf on the base, main removes it, the
# feature branch never touches the file, and the update merge from main (clean)
# is edited to put the value back. Only the remerge view shows that: the value
# is unchanged against the first parent and the file has no conflict.
make_clean_readd_repo() {
    local d=$1
    printf '%s\n' "$LINE" >"$d/clean.conf"
    git -C "$d" add -A && git -C "$d" commit -q -m "msg-sentinel base"
    git -C "$d" checkout -q -b feature
    printf 'f\n' >"$d/feature.txt"
    git -C "$d" add -A && git -C "$d" commit -q -m feature
    git -C "$d" checkout -q main
    git -C "$d" rm -q clean.conf && git -C "$d" commit -q -m remove
    git -C "$d" checkout -q feature
    git -C "$d" merge -q --no-ff --no-commit main >/dev/null 2>&1 || { echo "error: the clean re-add fixture conflicted" >&2; return 1; }
    printf '%s\n' "$LINE" >"$d/clean.conf"
    git -C "$d" add -A && git -C "$d" commit -q -m "msg-sentinel update"
}
echo "== (q2) a value put back into a clean file by an update merge is caught"
emit openrouter
r=$(newrepo) || exit 1
if make_clean_readd_repo "$r"; then
    scan "$script" "$r" main feature
    expect_caught "q2/value put back into a clean file by an update merge" "$RULE" "$VALUE" $?
else bad "q2/fixture"; fi

echo "== (o) a merge with more than two parents fails closed"
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
for x in one two; do
    git -C "$r" checkout -q -b "$x" "$b"
    printf '%s\n' "$x" >"$r/$x.txt"
    git -C "$r" add -A && git -C "$r" commit -q -m "$x"
done
git -C "$r" checkout -q main
printf 'm\n' >"$r/m.txt"
git -C "$r" add -A && git -C "$r" commit -q -m mainline
git -C "$r" merge -q --no-ff one two -m octopus >/dev/null 2>&1
scan "$script" "$r" "$b" HEAD
rc=$?
if [ "$rc" -eq 1 ] && grep -q "more than two parents" "$work/out"; then ok "o/octopus merge fails closed"; else bad "o/octopus merge (exit $rc)"; fi

echo "== (b) clean range"
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
printf 'more text\n' >"$r/notes"
git -C "$r" add -A && git -C "$r" commit -q -m clean
scan "$script" "$r" "$b" HEAD
if [ "$?" -eq 0 ]; then ok "b: clean range exits 0"; else bad "b: clean range failed"; fi

echo "== (n) lookalikes do not trigger findings"
expect_clean_line() {
    local label=$1 line=$2 repo base rc
    repo=$(newrepo) || exit 1
    base=$(git -C "$repo" rev-parse HEAD)
    printf '%s\n' "$line" >"$repo/example.txt"
    git -C "$repo" add -A && git -C "$repo" commit -q -m lookalike
    scan "$script" "$repo" "$base" HEAD
    rc=$?
    [ "$rc" -eq 0 ] && ok "n/$label" || bad "n/$label (exit $rc)"
}

# The stock gcp-api-key allowlist still applies. The example is assembled here so
# no committed file carries the key shape.
expect_clean_line gcp_stock_example "example value AIza""Syabcdefghijklmnopqrstuvwxyz""1234567"

echo "== (n2) the vendored policy file scans clean and carries no provider key shape"
if grep -Eq 'AIza[0-9A-Za-z_-]{35}' "$config"; then bad "n2/no literal gcp example key in .gitleaks.toml"; else ok "n2/no literal gcp example key in .gitleaks.toml"; fi
policy_repo=$(newrepo) || exit 1
policy_base=$(git -C "$policy_repo" rev-parse HEAD)
cp "$config" "$policy_repo/vendored-policy.toml"
git -C "$policy_repo" add -A && git -C "$policy_repo" commit -q -m policy
scan "$script" "$policy_repo" "$policy_base" HEAD
if [ "$?" -eq 0 ]; then ok "n2/vendored policy file scans clean"; else bad "n2/vendored policy file scans clean"; fi

emit telegram
expect_clean_line telegram_short "example=${VALUE%?}"
expect_clean_line telegram_overlong_tail "example=${VALUE}-"
expect_clean_line telegram_overlong_id "example=0${VALUE}"
emit openrouter
expect_clean_line openrouter_unversioned "example=sk-or-${VALUE#sk-or-v1-}"
expect_clean_line openrouter_overlong "example=${VALUE}0"
expect_clean_line openrouter_hyphen_suffix "example=${VALUE}-"
# Low entropy keeps these cases below the built-in generic API-key threshold.
lookalike=$(printf 'cafe%.0s' {1..8})
expect_clean_line newsapi_overlong "NEWSAPI_KEY=${lookalike}0"
expect_clean_line newsapi_uppercase "NEWSAPI_KEY=$(printf '%s' "$lookalike" | tr 'a-f' 'A-F')"
expect_clean_line newsapi_lookalike_host "https://newsapi.org.example.invalid/v2/everything?apiKey=$lookalike"
expect_clean_line newsapi_bearer_without_context "Authorization: Bearer $lookalike"
expect_clean_line newsapi_x_api_key_without_context "X-Api-Key: $lookalike"
expect_clean_line newsapi_header_lookalike_host "https://newsapi.org.example.invalid/v2/everything X-Api-Key: $lookalike"
expect_clean_line newsapi_header_first_lookalike_host "curl -H 'Authorization: Bearer $lookalike' https://newsapi.org.example.invalid/v2/sources"
expect_clean_line newsapi_header_overlong "https://newsapi.org/v2/everything Authorization: Bearer ${lookalike}0"
if checksum=$(printf '%s' 'synthetic asset' | { md5sum 2>/dev/null || md5 -q; }); then
    expect_clean_line newsapi_unrelated_name "asset_md5=${checksum:0:32}"
else
    bad "n/newsapi_unrelated_name (could not generate MD5 fixture)"
fi

echo "== (i) fail closed on bad input"
scan "$script" "$r" 0000000000000000000000000000000000000000 HEAD
[ "$?" -eq 2 ] && ok "i: all-zero base exits 2" || bad "i: all-zero base"
scan "$script" "$r" "" HEAD
[ "$?" -eq 2 ] && ok "i: empty base exits 2" || bad "i: empty base"
scan "$script" "$r" 1111111111111111111111111111111111111111 HEAD
[ "$?" -eq 2 ] && ok "i: unknown base exits 2" || bad "i: unknown base"
scan "$script" "$r" "$b" nonexistent-ref
[ "$?" -eq 2 ] && ok "i: unknown head exits 2" || bad "i: unknown head"
scan "$script" "$r" "$b" HEAD "$work/missing-policy"
[ "$?" -eq 2 ] && ok "i: missing trusted directory exits 2" || bad "i: missing trusted directory"

echo "== (j) incomplete scans fail closed"
emit openrouter
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
git -C "$r" branch fixture-base "$b"
add_then_remove "$r"
scan "$script" "$r" "$b" HEAD
full_rc=$?
shallow=$work/shallow
if [ "$full_rc" -eq 1 ] && git clone -q --depth=1 --no-single-branch "file://$r" "$shallow" \
    && [ "$(git -C "$shallow" rev-parse --is-shallow-repository)" = true ] \
    && git -C "$shallow" cat-file -e "$b^{commit}" \
    && [ "$(git -C "$shallow" rev-parse HEAD)" = "$(git -C "$r" rev-parse HEAD)" ] \
    && [ "$(git -C "$shallow" rev-list --count "$b..HEAD")" -eq 1 ]; then
    scan "$script" "$shallow" "$b" HEAD
    rc=$?
    if [ "$rc" -eq 2 ] && grep -Fq 'shallow repositories' "$work/out" \
        && ! grep -Fq 'commits to scan:' "$work/out"; then
        ok "r2/#1 shallow range with both endpoints is rejected before enumeration"
    else bad "r2/#1 shallow range with both endpoints (exit $rc, want 2)"; fi
else bad "r2/#1 could not reproduce the shallow range with both endpoints"; fi

r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
printf 'a blob unique to this commit\n' >"$r/missing.txt"
git -C "$r" add -A && git -C "$r" commit -q -m missing-blob
blob=$(git -C "$r" rev-parse HEAD:missing.txt)
git -C "$r" rm -q missing.txt && git -C "$r" commit -q -m remove-blob
if rm "$r/.git/objects/${blob:0:2}/${blob:2}"; then
    scan "$script" "$r" "$b" HEAD
    if [ "$?" -eq 2 ] && grep -q '^error: git log pre-flight failed$' "$work/out"; then
        ok "j: a missing blob in an intermediate commit fails pre-flight"
    else bad "j: a missing blob did not fail pre-flight"; fi
else bad "j: could not remove fixture blob"; fi

r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
printf 'more text\n' >"$r/notes"
git -C "$r" add -A && git -C "$r" commit -q -m clean
mkdir "$work/bin"
{
    printf '#!%s\n' "$BASH"
    cat <<'EOF'
printf '%s\n' 'WRN [git] patch parsing failed: msg-sentinel' >&2
exit 0
EOF
} >"$work/bin/gitleaks"
chmod +x "$work/bin/gitleaks"
PATH=$work/bin:$PATH scan "$script" "$r" "$b" HEAD
if [ "$?" -eq 3 ] && grep -q '^error: gitleaks emitted diagnostics (exit 0)$' "$work/out" \
    && ! grep -Fq 'msg-sentinel' "$work/out"; then
    ok "j: diagnostics fail an exit-0 scan without printing raw stderr"
else bad "j: scanner diagnostics were ignored or printed verbatim"; fi

echo "== (c)/(d) exceptions"
emit openrouter
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
add_then_remove "$r"
findings_head=$(git -C "$r" rev-parse HEAD)
fp="app.conf:$RULE:sha256=$(hex64 "$VALUE")"
policy=$work/approved
mkdir "$policy"

scan_policy() {
    scan "$script" "$r" "$b" "$findings_head" "$policy"
}
printf '# exceptions\n%s\n' "$fp" >"$policy/.gitleaksignore"
printf '# Rotation log\nno date here: %s\n' "$fp" >"$policy/SECRETS-ROTATION.md"
scan_policy
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'line 2 ' "$work/out" && ! grep -qF -- "$fp" "$work/out"; then
    ok "d: undated exception fails, reports line number only"
else bad "d: undated exception (rc=$rc)"; fi

printf '# Rotation log\n2026-01-02 `%s` missing dash\n' "$fp" >"$policy/SECRETS-ROTATION.md"
scan_policy
[ "$?" -ne 0 ] && ok "d: wrong line form fails" || bad "d: wrong line form passed"

printf '# Rotation log\n- 2026-01-02 `%s`: rotated\n' "$fp" >"$policy/SECRETS-ROTATION.md"
scan_policy
rc=$?
if [ "$rc" -eq 0 ] && grep -q 'exceptions active: 1' "$work/out"; then ok "c: dated exception exits 0, count printed"; else bad "c: dated exception rc=$rc"; fi

printf 'not-a-fingerprint with spaces\n' >"$policy/.gitleaksignore"
scan_policy
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'line 1 ' "$work/out" && ! grep -q 'spaces' "$work/out"; then
    ok "d: malformed entry rejected by line number only"
else bad "d: malformed entry rc=$rc"; fi

echo "== (c2) exception line validation"
doc_case() { # LABEL EXPECT(pass|fail) ; SECRETS-ROTATION.md already written
    printf '%s\n' "$fp" >"$policy/.gitleaksignore"
    scan_policy
    local rc=$?
    if [ "$2" = pass ] && [ "$rc" -eq 0 ]; then ok "c2/$1"
    elif [ "$2" = fail ] && [ "$rc" -ne 0 ] && ! grep -qF -- "$fp" "$work/out"; then ok "c2/$1 rejected"
    else bad "c2/$1 (rc=$rc, expected $2)"; fi
}
printf '<!--\n- 2026-01-02 `%s`\n-->\n' "$fp" >"$policy/SECRETS-ROTATION.md"
doc_case "multi-line html comment" fail
printf '<!-- note -->\n- 2026-01-02 `%s`\n' "$fp" >"$policy/SECRETS-ROTATION.md"
doc_case "line after a closed comment" pass
printf ' - 2026-01-02 `%s`\n' "$fp" >"$policy/SECRETS-ROTATION.md"
doc_case "indented line" fail
printf -- '- 2999-01-01 `%s`\n' "$fp" >"$policy/SECRETS-ROTATION.md"
doc_case "future date" fail
printf -- '- 2026-02-30 `%s`\n' "$fp" >"$policy/SECRETS-ROTATION.md"
doc_case "impossible date" fail
printf -- '- 2026-01-02 `%s`\n' "$fp" >"$work/real-doc"
rm "$policy/SECRETS-ROTATION.md"
ln -s "$work/real-doc" "$policy/SECRETS-ROTATION.md"
doc_case "symlinked rotation doc" fail
rm "$policy/SECRETS-ROTATION.md"
printf -- '- 2026-01-02 `%s`\n' "$fp" >"$policy/SECRETS-ROTATION.md"

echo "== (t) tripwire, summary and commit count"
git -C "$r" checkout -qb tripwire "$findings_head"
printf '%s\n' "$fp" >"$r/.gitleaksignore"
printf 'Proposed rotation log with no entries\n' >"$r/SECRETS-ROTATION.md"
git -C "$r" add -A && git -C "$r" commit -q -m proposed-policy-change
GITHUB_STEP_SUMMARY=$work/summary scan "$script" "$r" "$b" HEAD "$policy"
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^::warning::' "$work/out" && grep -q 'commits to scan: 3' "$work/out" \
    && grep -q '.gitleaksignore' "$work/summary" && grep -qF -- "- 2026-01-02" "$work/summary"; then
    ok "t: warning, commit count and summary present"
else bad "t: tripwire (rc=$rc)"; fi
for wf in check.yml secret-scan.yml; do
    w=$(newrepo) || exit 1
    mkdir -p "$w/.github/workflows"
    printf 'name: changed\n' >"$w/.github/workflows/$wf"
    git -C "$w" add -A && git -C "$w" commit -q -m workflow
    GITHUB_STEP_SUMMARY=$work/wf-summary-$wf scan "$script" "$w" HEAD~1 HEAD
    rc=$?
    if [ "$rc" -eq 0 ] && grep '^::warning::' "$work/out" | grep -qF ".github/workflows/$wf" \
        && grep -qF -- "- \`.github/workflows/$wf\`" "$work/wf-summary-$wf"; then
        ok "t: a change to $wf warns"
    else bad "t: a change to $wf does not warn (rc=$rc)"; fi
done
scan "$script" "$r" HEAD HEAD
[ "$?" -eq 2 ] && ok "t: empty range exits 2" || bad "t: empty range"

echo "== (p) exceptions require base approval"
emit openrouter
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
add_then_remove "$r"
fp="app.conf:$RULE:sha256=$(hex64 "$VALUE")"
printf '%s\n' "$fp" >"$r/.gitleaksignore"
printf -- '- 2026-01-02 `%s` reviewed fixture\n' "$fp" >"$r/SECRETS-ROTATION.md"
git -C "$r" add -A && git -C "$r" commit -q -m proposed-exception
scan "$script" "$r" "$b" HEAD
expect_caught "p/PR adds its own dated exception" "$RULE" "$VALUE" $?

echo "== (q) approved value survives new commit IDs"
emit openrouter
r=$(newrepo) || exit 1
key="app.conf:$RULE:sha256=$(hex64 "$VALUE")"
printf '%s\n' "$key" >"$r/.gitleaksignore"
printf -- '- 2026-01-02 `%s` reviewed fixture\n' "$key" >"$r/SECRETS-ROTATION.md"
git -C "$r" add -A && git -C "$r" commit -q -m approve-exception
b=$(git -C "$r" rev-parse HEAD)
scan "$script" "$r" HEAD~1 "$b"
if [ "$?" -eq 0 ] && grep -q 'exceptions active: 0' "$work/out"; then
    ok "q: exception-only PR passes before the exception activates"
else bad "q: exception-only PR failed or activated its own exception"; fi
policy=$work/base-policy
mkdir "$policy"
cp "$r/.gitleaksignore" "$r/SECRETS-ROTATION.md" "$policy/"
git -C "$r" checkout -qb proposed
printf '%s\n' "$LINE" >"$r/app.conf"
git -C "$r" add -A && git -C "$r" commit -q -m persistent-fixture
proposed=$(git -C "$r" rev-parse HEAD)
scan "$script" "$r" "$b" "$proposed" "$policy"
[ "$?" -eq 0 ] && ok "q: approved value passes on the PR" || bad "q: approved value failed on the PR"

git -C "$r" checkout -q main
git -C "$r" merge -q --no-ff proposed -m merge-fixture
scan "$script" "$r" "$b" HEAD "$policy"
[ "$?" -eq 0 ] && ok "q: approved value passes after a merge commit" || bad "q: approved value failed after a merge commit"

git -C "$r" checkout -qb squash "$b"
git -C "$r" merge -q --squash proposed >/dev/null && git -C "$r" commit -q -m squash-fixture
squash=$(git -C "$r" rev-parse HEAD)
scan "$script" "$r" "$b" "$squash" "$policy"
if [ "$?" -eq 0 ] && [ "$squash" != "$proposed" ]; then
    ok "q: approved value passes after squash under a different SHA"
else bad "q: approved value failed after squash or retained the PR SHA"; fi

git -C "$r" mv app.conf other.conf && git -C "$r" commit -q -m rename-only
scan "$script" "$r" "$squash" HEAD "$policy"
rc=$?
if grep -Fq "file=$(file_id other.conf) line=1" "$work/out"; then
    expect_caught "q/rename-only commit reports at destination" "$RULE" "$VALUE" "$rc"
else bad "q/rename-only commit did not report the destination (exit $rc)"; fi

other="sk-or-v1-$(hex64 different-fixture)"
git -C "$r" checkout -qb different-value "$squash"
printf 'OPENROUTER_KEY=%s\n' "$other" >"$r/app.conf"
git -C "$r" add -A && git -C "$r" commit -q -m different-value
scan "$script" "$r" HEAD~1 HEAD "$policy"
expect_caught "q/different value at the same path, rule and line" "$RULE" "$other" $?

printf 'No dated entries\n' >"$policy/SECRETS-ROTATION.md"
scan "$script" "$r" "$b" "$proposed" "$policy"
if [ "$?" -eq 1 ] && grep -q 'line 1 has no valid dated entry' "$work/out" \
    && ! grep -qF -- "$key" "$work/out"; then
    ok "q: value fingerprint still requires a dated entry"
else bad "q: undated value fingerprint was not rejected by line number"; fi

echo "== round 2: one space between values of the same rule"
policy=$work/pair-policy
mkdir "$policy"
for shape in openrouter telegram_dash; do
    emit "$shape"
    first=$VALUE
    case "$shape" in
    openrouter) emit openrouter_bearer ;;
    telegram_dash) emit telegram_url ;;
    esac
    second=$VALUE
    r=$(newrepo) || exit 1
    b=$(git -C "$r" rev-parse HEAD)
    printf 'values: %s %s\n' "$first" "$second" >"$r/app.conf"
    git -C "$r" add -A && git -C "$r" commit -q -m two-values
    scan "$script" "$r" "$b" HEAD
    rc=$?
    found=$(grep -Fc "finding: rule=$RULE " "$work/out")
    if [ "$rc" -eq 1 ] && [ "$found" -eq 2 ]; then
        ok "r2/#3 $shape finds both values with one space"
    else bad "r2/#3 $shape finds $found values with one space (exit $rc, want two findings)"; fi

    fp="app.conf:$RULE:sha256=$(hex64 "$first")"
    printf '%s\n' "$fp" >"$policy/.gitleaksignore"
    printf -- '- 2026-01-02 `%s` reviewed fixture\n' "$fp" >"$policy/SECRETS-ROTATION.md"
    scan "$script" "$r" "$b" HEAD "$policy"
    rc=$?
    found=$(grep -Fc "finding: rule=$RULE " "$work/out")
    if [ "$found" -eq 1 ] && ! grep -Fq -- "$first" "$work/out"; then
        expect_caught "r2/#3 $shape approving the first leaves the second" "$RULE" "$second" "$rc"
    else bad "r2/#3 $shape approving the first leaves $found findings (exit $rc, want one finding)"; fi
done

# NewsAPI assignments: the boundary after the first key must not be consumed.
emit NEWSAPI_KEY
first=$VALUE
emit NEWS_API_KEY
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
printf 'NEWSAPI_KEY=%s NEWS_API_KEY=%s\n' "$first" "$VALUE" >"$r/app.env"
git -C "$r" add -A && git -C "$r" commit -q -m two-newsapi-values
scan "$script" "$r" "$b" HEAD
rc=$?
found=$(grep -Fc "finding: rule=$RULE " "$work/out")
if [ "$rc" -eq 1 ] && [ "$found" -eq 2 ]; then
    ok "r2/#3 newsapi assignments find both values with one space"
else bad "r2/#3 newsapi assignments find $found values with one space (exit $rc, want two findings)"; fi

emit telegram_dash
first=$VALUE
emit telegram_url
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
# The first candidate has an overlong tail. Its suffix includes the ID of a
# valid token, which must still be checked at the next colon.
printf 'context\nexample é=%s%s\n' "$first" "$VALUE" >"$r/app.conf"
git -C "$r" add -A && git -C "$r" commit -q -m overlapping-telegram-candidates
scan "$script" "$r" "$b" HEAD
rc=$?
if [ "$(grep -Fc "finding: rule=$RULE " "$work/out")" -eq 1 ] \
    && grep -Fq "file=$(file_id app.conf) line=2" "$work/out"; then
    expect_caught "r2/#3 Telegram finds a valid token overlapping an invalid candidate" "$RULE" "$VALUE" "$rc"
else bad "r2/#3 Telegram overlap did not yield one finding on line 2 (exit $rc)"; fi

echo "== (t) Telegram on the last line of a hunk with no final newline"
# Gitleaks then puts the whole hunk in Line, not just the match line.
policy=$work/eof-policy
mkdir "$policy"
for shape in telegram telegram_url telegram_dash telegram_min_id; do
    emit "$shape"
    r=$(newrepo) || exit 1
    b=$(git -C "$r" rev-parse HEAD)
    printf 'context\n%s' "$LINE" >"$r/app.env"
    git -C "$r" add -A && git -C "$r" commit -q -m no-final-newline
    scan "$script" "$r" "$b" HEAD
    rc=$?
    if grep -Fq "file=$(file_id app.env) line=2" "$work/out"; then
        expect_caught "t/$shape found on a last line without a newline" "$RULE" "$VALUE" "$rc"
    else bad "t/$shape not found on line 2 without a final newline (exit $rc)"; fi
    fp="app.env:$RULE:sha256=$(hex64 "$VALUE")"
    printf '%s\n' "$fp" >"$policy/.gitleaksignore"
    printf -- '- 2026-01-02 `%s` reviewed fixture\n' "$fp" >"$policy/SECRETS-ROTATION.md"
    scan "$script" "$r" "$b" HEAD "$policy"
    rc=$?
    if [ "$rc" -eq 0 ]; then ok "t/$shape value exception matches the full token"
    else bad "t/$shape value exception did not match (exit $rc)"; fi
done
emit telegram
r=$(newrepo) || exit 1
b=$(git -C "$r" rev-parse HEAD)
printf 'context\nexample=%s' "${VALUE%?}" >"$r/app.env"
git -C "$r" add -A && git -C "$r" commit -q -m short-no-final-newline
scan "$script" "$r" "$b" HEAD
if [ "$?" -eq 0 ]; then ok "t/short tail without a final newline stays clean"
else bad "t/short tail without a final newline was reported"; fi

echo "== (k) NewsAPI header exceptions hash only the key"
policy=$work/newsapi-policy
mkdir "$policy"
for shape in newsapi_bearer newsapi_header_first; do
    emit "$shape"
    r=$(newrepo) || exit 1
    b=$(git -C "$r" rev-parse HEAD)
    add_then_remove "$r"
    fp="app.conf:$RULE:sha256=$(hex64 "$VALUE")"
    printf '%s\n' "$fp" >"$policy/.gitleaksignore"
    printf -- '- 2026-01-02 `%s` reviewed fixture\n' "$fp" >"$policy/SECRETS-ROTATION.md"
    scan "$script" "$r" "$b" HEAD "$policy"
    rc=$?
    if [ "$shape" = newsapi_header_first ]; then
        # The vendored rules independently flag curl's authentication header.
        if [ "$rc" -eq 1 ] && grep -Fq 'finding: rule=curl-auth-header ' "$work/out" \
            && ! grep -Fq "finding: rule=$RULE " "$work/out"; then
            ok "k/$shape: the key exception applies only to the NewsAPI rule"
        else bad "k/$shape: expected only the independent curl finding"; fi
    elif [ "$rc" -eq 0 ]; then
        ok "k/$shape: only the captured key is hashed"
    else bad "k/$shape: value exception did not apply"; fi
done

echo "== (e) mutants"
mut=$work/mutant-tree.sh
sed -e 's|git --log-opts="\$\*"|dir .|' -e 's| --no-banner "\$tmp/source"| --no-banner|' "$script" >"$mut"
if cmp -s "$script" "$mut"; then bad "e: tree-only mutant did not apply"
elif ! all_exit "$script" 1; then bad "e: real script misses a shape"
elif all_exit "$mut" 0; then ok "e: tree-only mutant exits 0 on a removed canary (real miss); test detects it"
else bad "e: tree-only mutant did not exit 0 everywhere"; fi

mut3=$work/mutant-nopathspec.sh
sed 's|"${conflict_specs\[@\]}"||' "$script" >"$mut3"
emit openrouter
r=$(newrepo) || exit 1
if cmp -s "$script" "$mut3"; then bad "g: no-pathspec mutant did not apply"
elif ! make_guard_repo "$r"; then bad "g: mutant fixture"
else
    scan "$mut3" "$r" main feature
    rc=$?
    if [ "$rc" -eq 1 ]; then ok "g: no-pathspec mutant re-reports main's value; test detects it"; else bad "g: no-pathspec mutant exited $rc"; fi
fi

mut4=$work/mutant-noremerge.sh
sed 's|--diff-merges=remerge --no-renames "\$base..\$head"|--no-renames "$base..$head"|' "$script" >"$mut4"
emit openrouter
r=$(newrepo) || exit 1
if cmp -s "$script" "$mut4"; then bad "q2: no-remerge mutant did not apply"
elif ! make_clean_readd_repo "$r"; then bad "q2: mutant fixture"
else
    scan "$mut4" "$r" main feature
    rc=$?
    if [ "$rc" -eq 0 ]; then ok "q2: no-remerge mutant misses the clean re-add (real miss); test detects it"; else bad "q2: no-remerge mutant exited $rc"; fi
fi

mut5=$work/mutant-nosecondpass.sh
sed 's|^    second_merges+=("\$m")$|    :|' "$script" >"$mut5"
r=$(newrepo) || exit 1
if cmp -s "$script" "$mut5"; then bad "c3: no-second-pass mutant did not apply"
elif ! make_conflict_repo "$r" "$anchored_value"; then bad "c3: mutant fixture"
else
    scan "$mut5" "$r" main feature "$work/empty-policy" "$work/anchored.toml"
    rc=$?
    if [ "$rc" -eq 0 ]; then ok "c3: no-second-pass mutant misses the anchored rule (real miss); test detects it"; else bad "c3: no-second-pass mutant exited $rc"; fi
fi

mut2=$work/mutant-nomerge.sh
sed -e 's| --diff-merges=remerge||' -e 's| --diff-merges=first-parent||' "$script" >"$mut2"
if cmp -s "$script" "$mut2"; then bad "e: no-merge mutant did not apply"
elif ! merge_exit "$script" 1; then bad "e: real script misses merge case"
elif merge_exit "$mut2" 0; then ok "e: no-merge mutant exits 0 on a merge-only value (real miss); test detects it"
else bad "e: no-merge mutant did not exit 0"; fi

echo "== round 2: fixture setup must stop before Git"
mkdir "$work/setup-bin"
{
    printf '#!%s\n' "$BASH"
    cat <<'EOF'
if [[ $SETUP_FAIL = work || $# -gt 1 ]]; then
    # Keep the unguarded baseline inside scratch space too.
    printf '%s\n' "$SETUP_FAILED_DIR"
    exit 1
fi
exec "$REAL_MKTEMP" "$@"
EOF
} >"$work/setup-bin/mktemp"
{
    printf '#!%s\n' "$BASH"
    cat <<'EOF'
printf 'git called\n' >>"$SETUP_GIT_TRACE"
exit 1
EOF
} >"$work/setup-bin/git"
chmod +x "$work/setup-bin/mktemp" "$work/setup-bin/git"
# Exercise the setup and first repo allocation. The shim never invokes real Git.
sed '/^# scan SCRIPT/,$d' "$root/tests/gitleaks-commits-test.sh" >"$work/setup-probe.sh"
printf '\nr=$(newrepo) || exit "$?"\n' >>"$work/setup-probe.sh"
real_mktemp=$(command -v mktemp)
for allocation in work repo; do
    mkdir "$work/failed-$allocation"
    : >"$work/setup-git-trace"
    PATH=$work/setup-bin:$PATH SETUP_FAIL=$allocation SETUP_GIT_TRACE=$work/setup-git-trace \
        SETUP_FAILED_DIR=$work/failed-$allocation REAL_MKTEMP=$real_mktemp \
        "$BASH" "$work/setup-probe.sh" >"$work/setup-out" 2>&1
    rc=$?
    if [ -s "$work/setup-git-trace" ]; then
        bad "r2/#7 $allocation mktemp failure attempted Git (exit $rc)"
    elif [ "$rc" -ne 0 ]; then
        ok "r2/#7 $allocation mktemp failure aborts before Git"
    else bad "r2/#7 $allocation mktemp failure exited 0"; fi
done

echo
# Repeat the failures last: build logs often keep only the tail.
for name in "${failed_names[@]}"; do echo "FAILED: $name"; done
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
