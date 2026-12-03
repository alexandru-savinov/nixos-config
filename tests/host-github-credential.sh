#!/usr/bin/env bash
set -Eeuo pipefail

launcher=${1:?absolute path of the built launcher with the mock gh}
real_launcher=${2:?absolute path of the built launcher with the pinned gh}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'printf "Host GitHub credential test failed at line %s\n" "$LINENO" >&2; cat stderr mock-error 2>/dev/null || true' ERR
cd -- "$work"

request=$'protocol=https\nhost=github.com\n'
expected="$request"$'username=x-access-token\npassword=fixture-token'
mkdir ambient
printf 'aliases:\n  api: "!false"\n' > ambient/config.yml
printf 'printf "startup ran\\n" > startup-ran\n' > "$work/startup"
printf '#!%s\nprintf "caller program ran\\n" > ambient-program-ran\n' "$BASH" > ambient/program
chmod +x ambient/program
ln -s program ambient/cat
ln -s program ambient/git
env -u HOME "$BASH" -p -c 'printf "%s\n" ~' > passwd-home
pwd -P > expected-cwd
export TERM=xterm-256color COLORTERM=truecolor NO_COLOR=1 LANG=POSIX

launch() {
  env BASH_ENV="$work/startup" ENV="$work/startup" PATH="$work/ambient" HOME="$work/ambient" \
    GH_CONFIG_DIR="$work/ambient" GH_TOKEN=ambient-token GH_HOST=other.example \
    GITHUB_TOKEN=ambient-token GH_DEBUG=api GH_REPO=other.example/owner/repo \
    GH_PROMPT_DISABLED=0 GH_PAGER="$work/ambient/program" PAGER="$work/ambient/program" \
    GH_EDITOR="$work/ambient/program" GIT_EDITOR="$work/ambient/program" \
    VISUAL="$work/ambient/program" EDITOR="$work/ambient/program" \
    GH_BROWSER="$work/ambient/program" BROWSER="$work/ambient/program" \
    XDG_CONFIG_HOME="$work/ambient" XDG_DATA_HOME="$work/ambient" LC_ALL=C \
    GIT_CONFIG_COUNT=4 HTTPS_PROXY=http://other.example "$launcher" "$@"
}

refuse() {
  local status=0
  launch "$@" > stdout 2> stderr || status=$?
  [[ $status == 1 && ! -s stdout && -s stderr && ! -e calls && ! -e mock-error ]]
}

fail_get() {
  local input=$1 status=0
  shift
  launch auth git-credential get "$@" <<< "$input" > stdout 2> stderr || status=$?
  [[ $status == 1 && $(cat stdout) == quit=true && ! -e mock-error ]]
}

git_fill() {
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_TERMINAL_PROMPT=1 \
    git credential fill <<< "$request" > stdout 2> stderr
}

refuse api user
grep -Fq 'credential file is missing, unreadable, or invalid' stderr
fail_get "$request"
grep -Fq 'credential file is missing, unreadable, or invalid' stderr
[[ ! -e calls ]]
echo 'Missing credential produces quit=true'

# Git must stop even when it has later helpers and prompting is enabled.
cat > gitconfig <<EOF
[credential]
  helper = "!echo premature >> $work/calls"
[credential "https://github.com"]
  helper =
  helper = $launcher auth git-credential
  helper = "!echo fallback >> $work/calls"
EOF
status=0
git_fill || status=$?
[[ $status != 0 && ! -s stdout && ! -e calls ]]
grep -Fq 'told us to quit' stderr
echo 'Git stops before later helpers or prompting'

# Store and erase have no dependency on the PAT or gh and ignore the payload.
for op in store erase; do
  launch auth git-credential "$op" <<< "$expected"$'\n' > stdout 2> stderr
  [[ ! -s stdout && ! -s stderr && ! -e calls && ! -e mock-error ]]
done
echo 'Git store and erase are local no-ops'

printf 'fixture-token\n' > fixture-pat
touch wrong-uid
refuse api user
grep -Fq 'run the managed gh as the configured account' stderr
fail_get "$request"
grep -Fq 'run the managed gh as the configured account' stderr
[[ ! -e startup-ran && ! -e calls ]]
rm wrong-uid
echo 'Wrong UID is denied before gh or shell startup hooks run'

refuse auth token
refuse auth status --show-token
refuse auth status -t
refuse auth status --hostname github.com -t
for subcommand in login logout refresh setup-git switch; do
  refuse auth "$subcommand"
done
for subcommand in extension extensions ext alias codespace cs gpg-key ssh-key secret variable browse; do
  refuse "$subcommand" list
done
refuse config set editor false
refuse --help=false auth token
refuse --hostname github.com auth token
refuse config --help=false set editor false
refuse --help=false ext list
refuse repo clone owner/repo -- --config=core.editor=false
refuse repo clone owner/repo -- -qc core.editor=false
refuse repo clone owner/repo -- --templ local-template
refuse gist clone 1234 -- --upload-pack=false
refuse api user --verbose
refuse api user --jq .
refuse api user --template '{{.}}'
refuse api user --header 'Host: other.example'
refuse api user --input fixture-pat
refuse api user --field value=@fixture-pat
refuse api 'repos/{owner}/{repo}'
echo 'Token-output, config, subprocess, and unsafe API arguments are refused'

refuse api user --hostname other.example
refuse api --hostname=other.example user
refuse api user -h other.example
refuse api user -hother.example
refuse api user -h=other.example
refuse auth status --hostname other.example
refuse auth status -h other.example
refuse api https://other.example/repos/owner/repo
refuse api https://github.com@other.example/user
refuse api //other.example/user
refuse api other.example/owner/repo
refuse api --repo other.example/owner/repo user
refuse pr view https://other.example/owner/repo/pull/1
refuse pr view https://github.com.other.example/owner/repo/pull/1
refuse pr view //other.example/owner/repo/pull/1
refuse pr list --repo=other/owner/repo
refuse issue list --repo other.example/owner/repo
refuse issue list -Rother.example/owner/repo
refuse pr view -wRother/owner/repo 1
refuse repo view other.example/owner/repo
refuse repo view --json name intranet/owner/repo
refuse repo clone --no-upstream intranet/owner/repo
refuse repo clone git@other.example:owner/repo.git
refuse repo clone file:///tmp/repository
refuse config get git_protocol --host=other.example
refuse issue create --body 'See https://github.com/owner/repo and https://other.example/issue'
refuse api user --raw-field 'note=https://other.example/'
fail_get $'protocol=https\nhost=other.example\n'
fail_get $'protocol=http\nhost=github.com\n'
fail_get "$request"$'url=https://other.example\n'
fail_get "$request" --help
[[ ! -e calls ]]
echo 'Other-host and invalid Git requests are refused before gh runs'

launch api user
launch api -i user --hostname github.com
launch api graphql -X POST --input - <<< '{}'
launch auth status -hgithub.com
launch pr create --title 'Fix the launcher' --body-file pr-body.md
launch --help=false pr view https://github.com/owner/repo/pull/1
launch issue list -Rgithub.com/owner/repo
launch repo view owner/repo
launch repo clone owner/repo -- --depth=1
launch run list
launch workflow list
launch workflow view ci.yml
launch release view v1.2.3
launch search repos fixture
launch config get git_protocol
launch auth git-credential get <<< "$request"$'username=git\n' > stdout
[[ $(cat stdout) == "$expected" && ! -e startup-ran && ! -e ambient-program-ran && ! -e mock-error ]]
cat > expected-calls <<'EOF'
api user
api -i user
api --method=POST --input=- graphql
auth status --hostname github.com
pr create --title Fix the launcher --body-file pr-body.md
--help=false pr view https://github.com/owner/repo/pull/1
issue list -Rgithub.com/owner/repo
repo view owner/repo
repo clone owner/repo -- --depth=1
run list
workflow list
workflow view ci.yml
release view v1.2.3
search repos fixture
config get git_protocol
auth git-credential get
EOF
cmp calls expected-calls
echo 'Ordinary gh commands preserve argv and cwd and use the passwd home and pinned environment'
echo 'Editor and browser commands exit 1 without running caller programs'
rm calls
git_fill
[[ $(cat stdout) == "$expected" && $(cat calls) == 'auth git-credential get' && ! -e mock-error ]]
"$real_launcher" auth git-credential get <<< "$request" > stdout
[[ $(cat stdout) == "$expected" ]]
[[ $("$real_launcher" config get git_protocol) == https ]]
echo 'Built launcher passes Git get with mock and pinned gh'

for mode in failed wrong-host missing-password wrong-password nul-byte; do
  printf '%s\n' "$mode" > gh-mode
  rm calls
  fail_get "$request"
  [[ $(cat calls) == 'auth git-credential get' ]]
  if [[ $mode == failed || $mode == nul-byte ]]; then
    [[ $(cat stderr) == 'host-github-credential: GitHub CLI credential lookup failed' ]]
  else
    [[ $(cat stderr) == 'host-github-credential: GitHub CLI returned an invalid Git credential' ]]
  fi
done
printf 'failed\n' > gh-mode
rm calls
status=0
git_fill || status=$?
[[ $status != 0 && ! -s stdout && $(cat calls) == 'auth git-credential get' && ! -e mock-error ]]
grep -Fq 'told us to quit' stderr
echo 'Upstream failure and malformed Git credentials produce quit=true'
