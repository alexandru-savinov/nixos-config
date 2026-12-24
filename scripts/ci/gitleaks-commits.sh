#!/usr/bin/env bash
# Secret scan over every commit in BASE..HEAD (not just the final tree), so a
# value that is added and later removed inside one change is still caught.
#
# usage: gitleaks-commits.sh BASE HEAD CONFIG TRUSTED_DIR
#   Run from inside the repository to scan. Pass a trusted Gitleaks config
#   and a directory populated from the trusted base checkout. The scan range
#   selects commits only. Exception policy comes from TRUSTED_DIR.
#
# Exit codes: 0 clean, 1 findings or invalid exception, 2 unusable input
# (including an empty range), anything else is a gitleaks failure.
#
# Findings print only the rule ID, commit, hashed file ID and line number.
# Raw paths stay private for exception matching.
#
# Exceptions live in TRUSTED_DIR/.gitleaksignore, one per line, in the form
# <path>:<rule-id>:sha256=<64-hex digest of the captured value>.
# Each must appear in TRUSTED_DIR/SECRETS-ROTATION.md, on a line
# starting at column 0 and outside any HTML comment, of the exact form
#   - YYYY-MM-DD `<fingerprint>`
# with a real calendar date that is not in the future. Invalid entries are
# reported by line number only.
#
# The Git pre-flight and Gitleaks diagnostics catch reported failures. A
# silent stop inside Gitleaks' patch parser can still leave a partial scan.
# Patch-fragment scanning misses a NewsAPI header-only edit when the URL is
# on an unchanged line. The policy-file tripwire compares range endpoints,
# so a policy edit reverted inside the range does not warn. The scan itself
# still covers every commit in the range.
set -euo pipefail

# Isolate git from ambient and repository-controlled configuration.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1
unset GIT_CONFIG_PARAMETERS
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=core.attributesFile GIT_CONFIG_VALUE_0=/dev/null

if [ "$#" -ne 4 ]; then
    echo "usage: gitleaks-commits.sh BASE HEAD CONFIG TRUSTED_DIR" >&2
    exit 2
fi
base=$1
head=$2
config=$3
trusted_dir=$4

if [ -z "$base" ] || [ -z "${base//0/}" ]; then
    echo "error: no trusted lower bound (BASE is empty or all zeros)" >&2
    exit 2
fi
if ! shallow=$(git rev-parse --is-shallow-repository 2>/dev/null); then
    echo "error: could not determine whether the repository is shallow" >&2
    exit 2
fi
if [ "$shallow" != false ]; then
    echo "error: shallow repositories cannot be scanned; fetch full history" >&2
    exit 2
fi
resolve_commit() {
    git rev-parse --verify --end-of-options "${1}^{commit}" 2>/dev/null || {
        echo "error: $2 is not a commit in this repository" >&2
        return 2
    }
}
base=$(resolve_commit "$base" BASE)
head=$(resolve_commit "$head" HEAD)
if [ ! -f "$config" ] || [ ! -r "$config" ]; then
    echo "error: CONFIG must be a readable file" >&2
    exit 2
fi
# Gitleaks skips fragments whose path equals the config argument.
case "$config" in /*) ;; *) config="$(pwd -P)/$config" ;; esac
if [ ! -d "$trusted_dir" ] || [ ! -r "$trusted_dir" ] || [ ! -x "$trusted_dir" ]; then
    echo "error: TRUSTED_DIR must be a readable and searchable directory" >&2
    exit 2
fi
count=$(git rev-list --count "$base..$head")
if [ "$count" -eq 0 ]; then
    echo "error: the range $base..$head contains no commits" >&2
    exit 2
fi
echo "commits to scan: $count"
# Merges are scanned against the automatic remerge of their parents (below),
# which is defined for two parents only: refuse a merge with more.
octopus=$(git rev-list --min-parents=3 "$base..$head")
if [ -n "$octopus" ]; then
    echo "error: the range has a merge with more than two parents; it cannot be scanned" >&2
    exit 1
fi

rotation_doc=SECRETS-ROTATION.md
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
tmp=$(mktemp -d)
trap 'find "$tmp" -xdev -delete' EXIT

# --- tripwire: files that can weaken or bypass the scan -------------------
touched=()
for p in .gitleaksignore .gitleaks.toml scripts/ci/gitleaks-commits.sh \
    .github/workflows/check.yml .github/workflows/secret-scan.yml SECRETS-ROTATION.md; do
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
value_fp_re='^[^:[:space:][:cntrl:]]+:[^:[:space:][:cntrl:]]+:sha256=[0-9a-f]{64}$'

copy_trusted_file() {
    local name=$1 output=$2 path=$trusted_dir/$1
    if [ -L "$path" ] || { [ -e "$path" ] && { [ ! -f "$path" ] || [ ! -r "$path" ]; }; }; then
        echo "error: $name in TRUSTED_DIR must be a readable regular file" >&2
        return 2
    fi
    if [ -f "$path" ]; then
        cat <"$path" >"$output"
    else
        : >"$output"
    fi
}
copy_trusted_file .gitleaksignore "$tmp/base-ignore"
copy_trusted_file "$rotation_doc" "$tmp/rotation-log"
: >"$tmp/native-ignore"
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
        if [[ ! $line =~ $value_fp_re ]]; then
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
            matched+=("${found:2:10} (.gitleaksignore line $lineno)")
            printf '%s\n' "$line" >>"$tmp/value-exceptions"
        fi
    done <"$tmp/base-ignore"
fi
echo "gitleaks exceptions active: $active"
if [ "$active" -gt 0 ]; then
    {
        echo '### Secret scan: active exceptions'
        for entry in ${matched[@]+"${matched[@]}"}; do echo "- $entry"; done
        echo
    } >>"$summary"
fi
if [ "$bad" -ne 0 ]; then
    exit 1
fi

# --- scan ------------------------------------------------------------------
# Force text patches without diff drivers. Compare each merge to an automatic
# remerge of its parents: a clean merge (such as updating a branch from main)
# shows nothing, while anything added while editing the merge shows. Represent
# renames as deletions and additions at the new path.
log_args=(--text --no-textconv --no-ext-diff --diff-merges=remerge --no-renames "$base..$head")

# The remerge view shows a line kept from a conflict region as context, so a
# value a resolution carries back (for example one main had removed) is not an
# added line there. For every merge, a second pass compares the merge with its
# first parent, limited to two kinds of file: those git reports as conflicted,
# and those where the merge differs from git's automatic merge of its parents
# (what the resolution changed, including renamed sides such as "fd~<commit>").
# The conflicted files are also compared with the second parent, so a value the
# first parent kept through a conflict (one main had removed) shows too. These
# passes also use the real file name, so a rule with a start-anchored path fires
# on a conflicted file although the remerge view names it "b/<path>": such rules
# need no "b/" variant. Other files keep the remerge view only. Both lists come from
# `git merge-tree --write-tree --name-only -z --no-messages` (Git >= 2.38) on the
# parents' commit ids: exit 0 clean, exit 1 conflicts, anything else stops the
# scan. Names must be plain (letters, digits and . _ + @ / ~ -, not starting
# with -), because they become literal pathspecs in a space-joined option string.
safe_path_re='^[A-Za-z0-9._+@/~][A-Za-z0-9._+@/~-]*$'
: >"$tmp/conflicted"
: >"$tmp/conflicted-both"
second_merges=()
# Captured first, so a rev-list failure stops the scan instead of skipping merges.
merges=$(git rev-list --min-parents=2 "$base..$head")
while IFS= read -r m; do
    [ -n "$m" ] || continue
    p1=$(git rev-parse --verify "$m^1^{commit}")
    p2=$(git rev-parse --verify "$m^2^{commit}")
    mt_rc=0
    git merge-tree --write-tree --name-only -z --no-messages "$p1" "$p2" \
        >"$tmp/merge-tree" 2>"$tmp/merge-tree-stderr" || mt_rc=$?
    if { [ "$mt_rc" -ne 0 ] && [ "$mt_rc" -ne 1 ]; } || [ -s "$tmp/merge-tree-stderr" ]; then
        echo "error: git merge-tree failed for merge $m (exit $mt_rc)" >&2
        exit 2
    fi
    mapfile -d '' -t entries <"$tmp/merge-tree"
    if [ "${#entries[@]}" -lt 1 ] || [[ ! ${entries[0]} =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
        echo "error: git merge-tree gave no tree for merge $m" >&2
        exit 2
    fi
    conflicted=()
    if [ "$mt_rc" -eq 1 ]; then conflicted=("${entries[@]:1}"); fi
    if [ "${#conflicted[@]}" -eq 0 ] &&
        git log -1 --format= -p --text --no-textconv --no-ext-diff --diff-merges=remerge --no-renames "$m" |
        grep -q '^remerge CONFLICT'; then
        echo "error: merge $m shows a conflict but no conflicted files were listed" >&2
        exit 2
    fi
    if ! git diff --no-ext-diff --no-renames --name-only -z "${entries[0]}" "$m" >"$tmp/resolved" 2>"$tmp/resolved-stderr" ||
        [ -s "$tmp/resolved-stderr" ]; then
        echo "error: could not compare merge $m with its automatic merge" >&2
        exit 2
    fi
    mapfile -d '' -t resolved <"$tmp/resolved"
    files=("${conflicted[@]}" "${resolved[@]}")
    [ "${#files[@]}" -gt 0 ] || continue
    for f in "${files[@]}"; do
        if [[ ! $f =~ $safe_path_re ]]; then
            echo "error: unsafe conflicted file name in merge $m" >&2
            exit 2
        fi
        printf '%s\t%s\n' "$m" "$f" >>"$tmp/conflicted"
    done
    for f in "${conflicted[@]}"; do printf '%s\t%s\n' "$m" "$f" >>"$tmp/conflicted-both"; done
    second_merges+=("$m")
done <<<"$merges"
sort -u -o "$tmp/conflicted" "$tmp/conflicted"

# Write the private exception key and safe finding metadata. Telegram's
# candidate ends at the colon. EndColumn gives the byte offset of its tail in
# the match line, where we can check the length and boundary without skipping
# any other candidate. Line usually holds only the match line, with a leading
# newline when it is not the first line of the hunk. When the match is on the
# last line of a hunk that has no final newline, Line holds the whole hunk up
# to the match, so take its last line and restore the leading newline.
# EndColumn must point just past the candidate in that line; if it does not,
# report the candidate without an exception key instead of dropping it. Keep
# a marker for rejected candidates so an empty report on a Gitleaks findings
# exit still signals a failure. The raw path and commit follow, for the key
# normalisation below; they never reach the output.
cat >"$tmp/report.tmpl" <<'EOF2'
{{ range . -}}
{{ $secret := .Secret -}}
{{ $unlocated := false -}}
{{ if and (eq .RuleID "telegram-bot-token-shape") (regexMatch "^[0-9]{8,}:$" $secret) -}}
{{ $line := .Line -}}
{{ if contains "\n" $line }}{{ $line = print "\n" (regexFind "[^\n]*$" $line) }}{{ end -}}
{{ if or (lt .EndColumn (len $secret)) (gt .EndColumn (len $line)) -}}
{{ $unlocated = true -}}
{{ else if ne (substr (int (sub .EndColumn (len $secret))) .EndColumn $line) $secret -}}
{{ $unlocated = true -}}
{{ end -}}
{{ $tail := "" -}}
{{ if not $unlocated }}{{ $tail = regexFind "^[A-Za-z0-9_-]{35}([^A-Za-z0-9_-]|$)" (substr .EndColumn (len $line) $line) }}{{ end -}}
{{ if and (not $unlocated) (or (gt (len $secret) 11) (not $tail)) -}}
{{ "-\t-\t-\t-\n" -}}
{{ continue -}}
{{ end -}}
{{ if not $unlocated }}{{ $secret = print $secret (substr 0 35 $tail) }}{{ end -}}
{{ end -}}
{{ $key := printf "%s:%s:sha256=%s" .File .RuleID (sha256sum $secret) -}}
{{ if and $secret (not $unlocated) (regexMatch "^[^:[:space:][:cntrl:]]+:[^:[:space:][:cntrl:]]+:sha256=[0-9a-f]{64}$" $key) }}{{ $key }}{{ else }}-{{ end }}
{{- "\t" -}}
{{ $location := printf "rule=%s commit=%s file=sha256:%.16s line=%d" .RuleID .Commit (sha256sum .File) .StartLine -}}
{{ regexReplaceAll "[^A-Za-z0-9._/:@+ `=-]" $location "?" }}
{{- "\t" }}{{ .Commit }}{{ "\t" }}{{ .File }}
{{ end -}}
EOF2

# Gitleaks also loads <source>/.gitleaksignore with an explicit ignore path.
# Give it an empty source directory and point Git at the original history.
# Use exit 3 internally to distinguish findings from a scanner error (exit 1).
mkdir "$tmp/source"
git_dir=$(git rev-parse --absolute-git-dir)
# Require empty diagnostics at warn level. On a findings exit allow the single
# timestamped "WRN leaks found: N" summary emitted by Gitleaks 8.28.0 and
# 8.30.1. Any other stderr, including Git or parser warnings, fails the scan.
# Never print raw diagnostics from the scan.
findings_summary='^[0-9]{1,2}:[0-9]{2}(AM|PM) WRN leaks found: [1-9][0-9]*$'
# scan_pass REPORT LOG_ARGS...: one Gitleaks pass; appends to REPORT; returns
# 0 clean or 3 findings, and exits on any failure.
scan_pass() {
    local out=$1 rc=0
    shift
    # Gitleaks prepends `log -p -U0` to --log-opts. Use the same working tree,
    # Git directory and arguments for the pre-flight.
    if ! GIT_DIR="$git_dir" GIT_WORK_TREE="$tmp/source" \
        git -C "$tmp/source" log -p -U0 "$@" >/dev/null 2>"$tmp/git-stderr" \
        || [ -s "$tmp/git-stderr" ]; then
        echo "error: git log pre-flight failed" >&2
        exit 2
    fi
    : >"$tmp/pass-report"
    GIT_DIR="$git_dir" GIT_WORK_TREE="$tmp/source" \
        gitleaks git --log-opts="$*" --config "$config" --ignore-gitleaks-allow \
            --gitleaks-ignore-path "$tmp/native-ignore" --log-level warn --no-color \
            --report-format template --report-template "$tmp/report.tmpl" --report-path "$tmp/pass-report" \
            --redact=0 --exit-code 3 --no-banner "$tmp/source" >/dev/null 2>"$tmp/gitleaks-stderr" || rc=$?
    if [ -s "$tmp/gitleaks-stderr" ] && {
        [ "$rc" -ne 3 ] || [ "$(wc -l <"$tmp/gitleaks-stderr")" -ne 1 ] ||
            [[ ! $(<"$tmp/gitleaks-stderr") =~ $findings_summary ]];
    }; then
        echo "error: gitleaks emitted diagnostics (exit $rc)" >&2
        exit 3
    fi
    if [ "$rc" -eq 3 ] && [ ! -s "$tmp/pass-report" ]; then rc=1; fi
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
        echo "error: gitleaks scan failed (exit $rc)" >&2
        exit 3
    fi
    cat "$tmp/pass-report" >>"$out"
    return "$rc"
}

report=$tmp/findings
: >"$report"
found=0
scan_pass "$report" "${log_args[@]}" || found=1
for m in "${second_merges[@]}"; do
    conflict_specs=()
    while IFS=$'\t' read -r cm cf; do
        [ "$cm" = "$m" ] && conflict_specs+=(":(literal)$cf")
    done <"$tmp/conflicted"
    scan_pass "$report" --text --no-textconv --no-ext-diff --diff-merges=first-parent --no-renames \
        --no-walk "$m" -- "${conflict_specs[@]}" || found=1
    both_specs=()
    while IFS=$'\t' read -r cm cf; do
        [ "$cm" = "$m" ] && both_specs+=(":(literal)$cf")
    done <"$tmp/conflicted-both"
    [ "${#both_specs[@]}" -gt 0 ] || continue
    # Against each parent in turn (Git prints "commit <merge> (from <parent>)").
    scan_pass "$report" --text --no-textconv --no-ext-diff --diff-merges=separate --no-renames \
        --no-walk "$m" -- "${both_specs[@]}" || found=1
done
if [ "$found" -eq 0 ]; then
    exit 0
fi

# One key per finding: in the remerge view a conflicted file is named
# "b/<path>" (Gitleaks' fallback when a conflict line ends the diff header),
# in the first-parent view "<path>". A "b/" name is mapped to <path> only when
# <path> is a conflicted file of that very merge. Each key and commit is
# reported once, and exceptions match the normalised key. Known edge: a real
# file "b/x" in a merge that also lists "x" is keyed as "x", so an exception for
# "x" also covers the same approved value in "b/x" (never an unapproved one).
rc=0
declare -A seen=()
while IFS=$'\t' read -r key location commit file; do
    [ "$location" != - ] || continue
    if [[ $file == b/* ]] && grep -Fxq -- "$commit"$'\t'"${file#b/}" "$tmp/conflicted"; then
        new=${file#b/}
        if [ "$key" != - ]; then key=$new${key#"$file"}; fi
        old_id=$(printf '%s' "$file" | sha256sum | cut -c1-16)
        new_id=$(printf '%s' "$new" | sha256sum | cut -c1-16)
        location=${location/file=sha256:$old_id/file=sha256:$new_id}
    fi
    id="$commit $key"
    [ "$key" != - ] || id="$commit $location"
    [ -z "${seen[$id]+x}" ] || continue
    seen[$id]=1
    if ! grep -Fxq -- "$key" "$tmp/value-exceptions"; then
        printf '  finding: %s\n' "$location"
        rc=1
    fi
done <"$report"
exit "$rc"
