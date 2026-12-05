#!/usr/bin/env bash
# Usage: review-secret-gate.sh BASE HEAD CONFIG, inside the repository.
set -eu
umask 077

# Keep Git and Gitleaks diagnostics private, including on setup failures.
exec 3>&1 >/dev/null 2>&1
result=error
tmp=
finish() {
    if [ -n "$tmp" ]; then
        rm -rf -- "$tmp" || result=error
    fi
    printf '%s\n' "$result" >&3
    case "$result" in
        clean) exit 0 ;;
        found) exit 1 ;;
        *) exit 2 ;;
    esac
}
trap finish EXIT
trap 'result=error; exit 2' HUP INT TERM

[[ $# -eq 3 ]] || exit 2
base=$1
head=$2
config=$3
[[ -f $config && -r $config && -s $config ]] || exit 2
case "$config" in
    /*) ;;
    *) config=$PWD/$config ;;
esac

case $(git rev-parse --show-object-format) in
    sha1) oid_length=40 ;;
    sha256) oid_length=64 ;;
    *) exit 2 ;;
esac
for oid in "$base" "$head"; do
    [[ ${#oid} -eq $oid_length && $oid =~ ^[0-9a-fA-F]+$ ]] || exit 2
    [[ $(git cat-file -t "$oid") == commit ]] || exit 2
done
[[ $(git rev-parse --is-shallow-repository) == false ]] || exit 2
count=$(git rev-list --count "$base..$head")
[[ $count -gt 0 ]] || exit 2

git_dir=$(git rev-parse --absolute-git-dir)
tmp=$(mktemp -d)
# Capture the reviewer's diff from the checkout, including headers, deletions
# and context. Use the checkout's Git settings for this command.
git diff --no-ext-diff --no-textconv "$base...$head" -- >"$tmp/review.diff" 2>"$tmp/diff-stderr"
[[ ! -s $tmp/diff-stderr ]] || exit 2

# Gitleaks also loads a native ignore file from the source directory, even
# with an explicit ignore path. Keep both sources of native ignores empty.
mkdir "$tmp/source"
: >"$tmp/native-ignore"
cd "$tmp/source"
export GIT_DIR=$git_dir GIT_WORK_TREE=$PWD GIT_INDEX_FILE=$tmp/index
export GIT_NO_REPLACE_OBJECTS=1 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export LC_ALL=C GIT_ATTR_NOSYSTEM=1
unset GIT_CONFIG_PARAMETERS GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.attributesFile GIT_CONFIG_VALUE_0=/dev/null

# Keep the patch options aligned with gitleaks-commits.sh. Gitleaks does not
# reliably propagate the Git subprocess status, so pre-flight its command.
log_args=(--text --no-textconv --no-ext-diff --diff-merges=first-parent --no-renames "$base..$head")
git -C "$tmp/source" log -p -U0 "${log_args[@]}" 2>"$tmp/log-stderr"
[[ ! -s $tmp/log-stderr ]] || exit 2

found=0
scan() {
    local source=$1 scan_status=0 report=$tmp/$1.json diagnostics=$tmp/$1.stderr
    local findings_summary='^[0-9]{1,2}:[0-9]{2}(AM|PM) WRN leaks found: [1-9][0-9]*$'
    shift
    gitleaks "$source" "$@" --config "$config" --ignore-gitleaks-allow \
        --gitleaks-ignore-path "$tmp/native-ignore" --redact=100 --no-banner --no-color --log-level=warn \
        --report-format=json --report-path="$report" --exit-code=10 \
        2>"$diagnostics" || scan_status=$?

    # The findings summary is expected at warn level. Other diagnostics can
    # indicate an incomplete scan even when the scanner exits successfully.
    [[ -s $report ]] || exit 2
    if [[ -s $diagnostics ]] && {
        [[ $scan_status -ne 10 || $(wc -l <"$diagnostics") -ne 1 ]] ||
            [[ ! $(<"$diagnostics") =~ $findings_summary ]];
    }; then
        exit 2
    fi
    case "$scan_status" in
        0) ;;
        10) found=1 ;;
        *) exit 2 ;;
    esac
}

scan git --log-opts="${log_args[*]}" "$tmp/source" </dev/null
scan stdin <"$tmp/review.diff"
if [[ $found -eq 1 ]]; then
    result=found
else
    result=clean
fi
