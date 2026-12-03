#!/usr/bin/env bash
set -euo pipefail

launcher=${1:-$(dirname "$0")/../modules/services/host-github-credential.sh}
launcher=$(cd -- "$(dirname "$launcher")" && pwd)/$(basename "$launcher")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
id_bin=$(command -v id)
account=$("$id_bin" -un)
export GH_TOKEN=ambient-test-token GH_HOST=wrong.example GH_DEBUG=api
export calls="$work/calls"
unset GH_REPO

printf '#!%s\n' "$BASH" > "$work/gh"
cat >> "$work/gh" <<'EOF'
printf 'called\n' >> "$calls"
[[ $GH_TOKEN == fixture-token && $GH_HOST == github.com && ! -v GH_DEBUG ]]
[[ $# == 2 && $1 == api && $2 == user ]]
EOF
chmod +x "$work/gh"
printf '#!%s\nexec %q -p %q %q %q %q %q "$@"\n' \
  "$BASH" "$BASH" "$launcher" "$work/gh" "$id_bin" "$account" "$work/missing" > "$work/launcher"
chmod +x "$work/launcher"

status=0
"$work/launcher" api user > "$work/stdout" 2> "$work/stderr" || status=$?
[[ $status == 1 && ! -s $work/stdout && ! -e $calls ]]
grep -Fq 'credential file is missing, unreadable, or invalid' "$work/stderr"

cat > "$work/gitconfig" <<EOF
[credential]
  helper = "!echo premature >> $calls"
[credential "https://github.com"]
  helper =
  helper = "$work/launcher auth git-credential"
  helper = "!echo fallback >> $calls"
EOF
status=0
printf 'protocol=https\nhost=github.com\n\n' | \
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_TERMINAL_PROMPT=0 \
  git -C "$work" credential fill > "$work/stdout" 2> "$work/stderr" || status=$?
[[ $status != 0 && ! -s $work/stdout && ! -e $calls ]]
grep -Fq 'credential file is missing, unreadable, or invalid' "$work/stderr"
grep -Fq 'told us to quit' "$work/stderr"

printf 'fixture-token\n' > "$work/missing"
status=0
printf 'protocol=https\nhost=other.example\n\n' | \
  "$work/launcher" auth git-credential get > "$work/stdout" 2> "$work/stderr" || status=$?
[[ $status == 1 && ! -e $calls && $(cat "$work/stdout") == quit=true ]]
grep -Fq 'the Git helper requires https://github.com' "$work/stderr"

status=0
"$work/launcher" api user --hostname other.example > "$work/stdout" 2> "$work/stderr" || status=$?
[[ $status == 1 && ! -s $work/stdout && ! -e $calls ]]
grep -Fq 'the managed gh requires github.com' "$work/stderr"

"$work/launcher" api user
[[ $(cat "$calls") == called ]]
echo 'Host GitHub launcher passed missing-file, Git fallback, host scope, and runtime token checks'
