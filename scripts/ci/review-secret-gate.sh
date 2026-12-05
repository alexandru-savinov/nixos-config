#!/usr/bin/env bash
# Usage: review-secret-gate.sh BASE HEAD [CONFIG], inside the repository.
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

[[ $# -eq 2 || $# -eq 3 ]] || exit 2
base=$1
head=$2
config=${3-}

export GIT_NO_REPLACE_OBJECTS=1 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_ATTR_NOSYSTEM=1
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

config_args=()
if [[ -n $config ]]; then
    case "$config" in
        /*) ;;
        *) config=$PWD/$config ;;
    esac
    if [[ -e $config || -L $config ]]; then
        [[ -f $config && -r $config ]] || exit 2
        config_args=(--config "$config")
    else
        # A path hidden by directory permissions is an error, too.
        parent=${config%/*}
        while [[ -n $parent && ! -e $parent && ! -L $parent ]]; do
            parent=${parent%/*}
        done
        [[ -d ${parent:-/} && -x ${parent:-/} ]] || exit 2
    fi
fi

# Gitleaks also looks for .gitleaksignore in its source directory. Give it an
# empty worktree while retaining access to the original Git objects.
GIT_DIR=$(git rev-parse --absolute-git-dir)
tmp=$(mktemp -d)
cd "$tmp"
export GIT_DIR GIT_WORK_TREE=$PWD
export GIT_INDEX_FILE=$PWD/index
unset GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML

# Include patches from merge commits and force text diffs for tracked content.
log_opts="--full-history --diff-merges=first-parent --text --no-textconv --no-ext-diff $base..$head"
scan_status=0
gitleaks git --log-opts="$log_opts" ${config_args[@]+"${config_args[@]}"} \
    --ignore-gitleaks-allow --redact=100 --no-banner --log-level=error \
    --report-format=json --report-path="$tmp/report.json" --exit-code=10 \
    2>"$tmp/diagnostics" || scan_status=$?

# Some Gitleaks versions log Git scan errors even when returning success.
[[ -s $tmp/report.json && ! -s $tmp/diagnostics ]] || exit 2
case "$scan_status" in
    0) result=clean ;;
    10) result=found ;;
esac
