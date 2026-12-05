#!/usr/bin/env bash
# Secret scan over every commit in BASE..HEAD (not just the final tree), so a
# value that is added and later removed inside one change is still caught.
#
# usage: gitleaks-commits.sh BASE HEAD CONFIG
#   Run from inside the repository to scan. CONFIG is an explicit gitleaks
#   config path (CI passes a copy taken from the trusted base ref).
#   GITLEAKS_TRUSTED_REF defaults to BASE and selects the exception files.
#
# Exit codes: 0 clean, 1 findings or invalid exception, 2 unusable input
# (including an empty range), anything else is a gitleaks failure.
#
# Output never contains matched values, matched lines or commit messages: only
# rule id, commit, path and line of each finding, sanitised.
#
# Exceptions live in the trusted ref's .gitleaksignore, one per line.
# Use <40-hex commit>:<path>:<rule-id>:<line> for an exact finding, or
# <path>:<rule-id>:sha256=<64-hex digest of the captured value> across commits.
# Each must appear in the trusted ref's SECRETS-ROTATION.md, on a line
# starting at column 0 and outside any HTML comment, of the exact form
#   - YYYY-MM-DD `<fingerprint>`
# with a real calendar date that is not in the future. Invalid entries are
# reported by line number only.
set -euo pipefail

# Isolate git from ambient and repository-controlled configuration.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1
unset GIT_CONFIG_PARAMETERS
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=core.attributesFile GIT_CONFIG_VALUE_0=/dev/null

if [ "$#" -ne 3 ]; then
    echo "usage: $0 BASE HEAD CONFIG" >&2
    exit 2
fi
base=$1
head=$2
config=$3

# Keep untrusted text from forming workflow commands or control sequences.
clean() { printf '%s' "$1" | tr -c 'A-Za-z0-9._/:@+ `=-' '?'; }

if [ -z "$base" ] || [ -z "${base//0/}" ]; then
    echo "error: no trusted lower bound (BASE is empty or all zeros)" >&2
    exit 2
fi
resolve_commit() {
    git rev-parse --verify --end-of-options "${1}^{commit}" 2>/dev/null || {
        echo "error: not a commit in this repository: $(clean "$1")" >&2
        return 2
    }
}
trusted=$(resolve_commit "${GITLEAKS_TRUSTED_REF-$base}")
base=$(resolve_commit "$base")
head=$(resolve_commit "$head")
if [ ! -f "$config" ]; then
    echo "error: config file not found: $(clean "$config")" >&2
    exit 2
fi
count=$(git rev-list --count "$base..$head")
if [ "$count" -eq 0 ]; then
    echo "error: the range $base..$head contains no commits" >&2
    exit 2
fi
echo "commits to scan: $count"

rotation_doc=SECRETS-ROTATION.md
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
tmp=$(mktemp -d)
trap 'find "$tmp" -xdev -delete' EXIT

# --- tripwire: files that can weaken or bypass the scan -------------------
touched=()
for p in .gitleaksignore .gitleaks.toml scripts/ci/gitleaks-commits.sh \
    scripts/ci/gitleaks-trusted-inputs.sh .github/workflows/check.yml SECRETS-ROTATION.md; do
    if ! git diff --quiet --no-ext-diff "$base" "$head" -- "$p"; then
        touched+=("$p")
    fi
done
if [ "${#touched[@]}" -gt 0 ]; then
    echo "::warning::this change touches secret-scan inputs: ${touched[*]}"
    {
        echo '### Secret scan: inputs touched by this change'
        for p in "${touched[@]}"; do echo "- \`$p\`"; done
        echo
    } >>"$summary"
fi

# --- exceptions ------------------------------------------------------------
valid_date() {
    local d=$1 n today
    [[ $d =~ $date_re ]] || return 1
    if n=$(date -d "$d" +%F 2>/dev/null); then
        :
    elif n=$(date -j -f %Y-%m-%d "$d" +%F 2>/dev/null); then
        :
    else
        return 1
    fi
    [ "$n" = "$d" ] || return 1
    today=$(date -u +%F)
    [[ ! "$d" > "$today" ]]
}
date_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
dated_re='^-[ ]([0-9]{4}-[0-9]{2}-[0-9]{2})[ ]`'
fp_re='^[0-9a-f]{40}:[^:[:space:][:cntrl:]]+:[^:[:space:][:cntrl:]]+:[0-9]+$'
value_fp_re='^[^:[:space:][:cntrl:]]+:[^:[:space:][:cntrl:]]+:sha256=[0-9a-f]{64}$'

copy_trusted_file() {
    local path=$1 output=$2 entry
    entry=$(git ls-tree "$trusted" -- "$path")
    case "$entry" in
        '') : >"$output" ;;
        '100644 blob '* | '100755 blob '*) git cat-file blob "$trusted:$path" >"$output" ;;
        *) echo "error: $path at the trusted ref must be a regular file" >&2; return 1 ;;
    esac
}
copy_trusted_file .gitleaksignore "$tmp/base-ignore"
copy_trusted_file "$rotation_doc" "$tmp/rotation-log"
: >"$tmp/commit-exceptions"
: >"$tmp/value-exceptions"

# Eligible rotation lines: column 0, outside HTML comments, real past date.
eligible=()
if [ -s "$tmp/base-ignore" ]; then
    in_comment=0
    while IFS= read -r doc || [ -n "$doc" ]; do
        doc=${doc%$'\r'}
        if [ "$in_comment" -eq 0 ] && [[ $doc =~ $dated_re ]] && valid_date "${BASH_REMATCH[1]}"; then
            eligible+=("$doc")
        fi
        rest=$doc
        while :; do
            if [ "$in_comment" -eq 1 ]; then
                case "$rest" in
                *'-->'*) rest=${rest#*-->}; in_comment=0 ;;
                *) break ;;
                esac
            else
                case "$rest" in
                *'<!--'*) rest=${rest#*<!--}; in_comment=1 ;;
                *) break ;;
                esac
            fi
        done
    done <"$tmp/rotation-log"
fi

active=0
bad=0
matched=()
if [ -s "$tmp/base-ignore" ]; then
    lineno=0
    while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno + 1))
        line=${line%$'\r'}
        case "$line" in '' | '#'*) continue ;; esac
        active=$((active + 1))
        if [[ $line =~ $fp_re ]]; then
            exception_list=$tmp/commit-exceptions
        elif [[ $line =~ $value_fp_re ]]; then
            exception_list=$tmp/value-exceptions
        else
            echo "error: .gitleaksignore line $lineno is not a supported fingerprint" >&2
            bad=1
            continue
        fi
        found=
        i=0
        while [ "$i" -lt "${#eligible[@]}" ]; do
            doc=${eligible[$i]}
            i=$((i + 1))
            rest=${doc:13}
            if [[ $rest == '`'"$line"'`'* ]]; then
                found=$doc
                break
            fi
        done
        if [ -z "$found" ]; then
            echo "error: .gitleaksignore line $lineno has no valid dated entry in $rotation_doc" >&2
            bad=1
        else
            matched+=("$found")
            printf '%s\n' "$line" >>"$exception_list"
        fi
    done <"$tmp/base-ignore"
fi
echo "gitleaks exceptions active: $active"
if [ "$active" -gt 0 ]; then
    {
        echo '### Secret scan: active exceptions'
        for doc in ${matched[@]+"${matched[@]}"}; do echo "- $(clean "$doc")"; done
        echo
    } >>"$summary"
fi
if [ "$bad" -ne 0 ]; then
    exit 1
fi

# --- scan ------------------------------------------------------------------
# --text overrides -diff/binary attributes; textconv and external diff drivers
# are not run; merge commits are shown against their first parent.
log_opts="--text --no-textconv --no-ext-diff --diff-merges=first-parent $base..$head"

# Write only the value fingerprint and sanitised metadata. The digest needs
# the original capture, so suppress the scanner's own stdout and stderr.
report=$tmp/findings
cat >"$tmp/report.tmpl" <<'EOF'
{{ range . -}}
{{ $key := printf "%s:%s:sha256=%s" .File .RuleID (sha256sum .Secret) -}}
{{ if and .Secret (regexMatch "^[^:[:space:][:cntrl:]]+:[^:[:space:][:cntrl:]]+:sha256=[0-9a-f]{64}$" $key) }}{{ $key }}{{ else }}-{{ end }}
{{- "\t" -}}
{{ $location := printf "rule=%s commit=%s file=%s line=%d fingerprint=%s" .RuleID .Commit .File .StartLine .Fingerprint -}}
{{ regexReplaceAll "[^A-Za-z0-9._/:@+ `=-]" $location "?" }}
{{ end -}}
EOF

# Gitleaks also loads <source>/.gitleaksignore with an explicit ignore path.
# Give it an empty source directory and point Git at the original history.
# Use exit 3 internally to distinguish findings from a scanner error (exit 1).
mkdir "$tmp/source"
git_dir=$(git rev-parse --absolute-git-dir)
if GIT_DIR="$git_dir" GIT_WORK_TREE="$tmp/source" \
    gitleaks git --log-opts="$log_opts" --config "$config" --ignore-gitleaks-allow \
        --gitleaks-ignore-path "$tmp/commit-exceptions" \
        --report-format template --report-template "$tmp/report.tmpl" --report-path "$report" \
        --redact=0 --exit-code 3 --no-banner "$tmp/source" >/dev/null 2>&1; then
    exit 0
else
    rc=$?
fi
if [ "$rc" -ne 3 ] || [ ! -s "$report" ]; then
    echo "error: gitleaks scan failed (exit $rc)" >&2
    exit 3
fi

rc=0
while IFS=$'\t' read -r key location; do
    if ! grep -Fxq -- "$key" "$tmp/value-exceptions"; then
        printf '  finding: %s\n' "$location"
        rc=1
    fi
done <"$report"
exit "$rc"
