#!/usr/bin/env bash
set -Eeuo pipefail

launcher=${1:?absolute path of the built launcher with the mock gh}
real_launcher=${2:?absolute path of the built launcher with the pinned gh}
zero_argc=${3:?absolute path of the zero-argc launcher fixture}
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

status=0
"$zero_argc" > stdout 2> stderr || status=$?
if [[ $status != 1 || -s stdout || $(cat stderr) != 'host-github-credential: could not start the launcher' ]]; then
  printf 'FAIL launcher with argc=0: expected startup failure, got status %s\n' "$status" >&2
  exit 1
fi
echo 'PASS launcher with argc=0: startup failure'

launch() {
  env BASH_ENV="$work/startup" ENV="$work/startup" PATH="$work/ambient" HOME="$work/ambient" \
    GH_CONFIG_DIR="$work/ambient" GH_TOKEN=ambient-token GH_HOST=other.example \
    GITHUB_TOKEN=ambient-token GH_DEBUG=api GH_REPO=other.example/owner/repo \
    GH_PROMPT_DISABLED=0 GH_TELEMETRY=log DO_NOT_TRACK=0 GH_PAGER="$work/ambient/program" PAGER="$work/ambient/program" \
    GH_EDITOR="$work/ambient/program" GIT_EDITOR="$work/ambient/program" \
    VISUAL="$work/ambient/program" EDITOR="$work/ambient/program" \
    GH_BROWSER="$work/ambient/program" BROWSER="$work/ambient/program" \
    XDG_CONFIG_HOME="$work/ambient" XDG_DATA_HOME="$work/ambient" LC_ALL=C \
    HOST_GITHUB_CREDENTIAL_VALIDATE=1 GIT_CONFIG_COUNT=4 HTTPS_PROXY=http://other.example "$launcher" "$@"
}

refuse() {
  local status=0
  launch "$@" > stdout 2> stderr || status=$?
  [[ $status == 1 && ! -s stdout && -s stderr && ! -e calls && ! -e mock-error ]]
}

pass() {
  printf '%s\0' "$@" > expected-argv
  launch "$@" > stdout 2> stderr
  [[ -e passed-argv && ! -e mock-error ]]
  rm expected-argv passed-argv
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

regression_failures=0
refuse_config_token() {
  local status=0
  "$real_launcher" "$@" > stdout 2> stderr || status=$?
  if [[ $status != 1 || -s stdout ]] || ! grep -Fq 'token configuration is disabled' stderr; then
    printf 'FAIL config validator (%s): status=%s, stdout bytes=%s, missing refusal\n' \
      "$*" "$status" "$(wc -c < stdout)" >&2
    regression_failures=1
  else
    printf 'PASS config validator (%s): refused before dispatch\n' "$*"
  fi
}
refuse_config_token config get oauth_token
refuse_config_token config get -h github.com oauth_token
refuse_config_token config get --host=GITHUB.COM -- oauth_token
refuse_config_token --help=false config get -hgithub.com oauth_token
refuse_config_token config get -h=github.com OAUTH_TOKEN
refuse_config_token config ls -hgithub.com oauth_token

touch inspect-config
for read_command in get list ls; do
  rm -f config-token
  argv=(--help=false config "$read_command" -hGITHUB.COM)
  if [[ $read_command == get ]]; then argv+=(git_protocol); fi
  if ! launch "${argv[@]}" > stdout 2> stderr || [[ ! -f config-token || $(cat config-token) != absent ]]; then
    printf 'FAIL config %s: mock gh received GH_TOKEN or failed\n' "$read_command" >&2
    regression_failures=1
  else
    printf 'PASS config %s: mock gh received no GH_TOKEN\n' "$read_command"
  fi
done
rm -f inspect-config config-token

touch inspect-helper-path
launch auth status > stdout 2> stderr
if [[ $(cat helper-path) != "$launcher" ]]; then
  printf 'FAIL launcher did not supply its absolute helper path to gh\n' >&2
  regression_failures=1
else
  printf 'PASS launcher passed its absolute helper path to gh\n'
fi
rm inspect-helper-path helper-path
[[ $regression_failures == 0 ]]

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
refuse repo fork --clone owner/repo -- --config=core.editor=false
refuse repo fork owner/repo --clone=true
refuse repo fork owner/repo --clone=1 --clone=false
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
refuse pr lock https://tenant.ghe.com/o/r/pull/1
refuse pr unlock https://tenant.ghe.com/o/r/pull/1
# The v2.83.2 PR diff handler passes the positional to the PR finder as a URL selector.
# https://github.com/cli/cli/blob/v2.83.2/pkg/cmd/pr/diff/diff.go#L99-L109
refuse pr diff https://tenant.ghe.com/o/r/pull/1
grep -Fq 'the managed gh requires github.com' stderr
refuse pr lock tenant.ghe.com:o/r
refuse pr lock tenant.ghe.com/o/r
refuse attestation verify oci://tenant.ghe.com/x --repo owner/repo
grep -Fq 'the managed gh requires github.com' stderr
refuse attestation verify oci://github.com --repo owner/repo
# The v2.83.2 download handler resolves OCI positionals through the artifact digester.
# https://github.com/cli/cli/blob/v2.83.2/pkg/cmd/attestation/download/download.go#L116-L126
refuse attestation download oci://tenant.ghe.com/o/image:tag --repo owner/repo
grep -Fq 'the managed gh requires github.com' stderr
refuse at trusted-root --tuf-url https://tenant.ghe.com/tuf
refuse issue close --comment 'https://other.example/free-text' https://other.example/owner/repo/issues/1
refuse pr list --repo=other/owner/repo
refuse issue list --repo other.example/owner/repo
refuse issue list -Rother.example/owner/repo
refuse pr view -wRother/owner/repo 1
refuse repo view other.example/owner/repo
refuse repo view 'github.com/ow ner/repo'
grep -Fq 'GitHub selectors must not contain whitespace' stderr
refuse repo view --json name intranet/owner/repo
refuse repo clone -u upstream intranet/owner/repo
refuse repo clone git@other.example:owner/repo.git
refuse repo clone file:///tmp/repository
refuse config get git_protocol --host=other.example
for host in other.example tenant.ghe.com; do
  refuse config get -h "$host" git_protocol
  refuse config get git_protocol "-h$host"
  refuse config list "-h=$host"
  refuse config list --host "$host"
  refuse at trusted-root --hostname "$host"
  refuse at trusted-root "--hostname=$host"
  refuse issue transfer 1 "$host/owner/repo"
  refuse repo new "$host/owner/repo"
  refuse repo sync --source "$host/owner/repo"
  refuse issue develop 1 --branch-repo "$host/owner/repo"
  refuse issue edit 1 "https://$host/owner/repo/issues/2"
done
for selector in \
  '' owner owner/ owner//repo github.com/owner/repo/extra \
  other/owner/repo tenant.ghe.com/owner/repo ghe.com/owner/repo \
  ' tenant.ghe.com/owner/repo' 'tenant.ghe.com /owner/repo' 'tenant.ghe.com/ow ner/repo' \
  'tenant.ghe.com/owner/re po' 'owner/repo ' 'github.com/ow ner/repo' \
  $'github.com/owner/\trepo' $'github.com/ow\nner/repo' $'github.com/owner/repo\xc2\xa0' \
  https://tenant.ghe.com/owner/repo https://github.com@tenant.ghe.com/owner/repo \
  https://www.github.com/owner/repo https://github.com/owner/repo/pull/1 \
  https://github.com/owner/re%20po https://github.com/a%2Fb/repo https:/github.com/owner/repo \
  git+ssh://git@tenant.ghe.com/owner/repo git@tenant.ghe.com:owner/repo.git; do
  refuse issue list --repo "$selector"
  refuse issue list "--repo=$selector"
  refuse issue list -R "$selector"
  refuse pr view "-wR=$selector" 1
done
refuse issue list -Rtenant.ghe.com/owner/repo
refuse issue list -Rtenant.ghe.com/owner/repo --repo owner/repo
refuse repo view -- tenant.ghe.com/owner/repo
refuse issue close --comment --repo=tenant.ghe.com/ignored/text -Rtenant.ghe.com/owner/repo 1
refuse search issues --repo owner/repo,tenant.ghe.com/owner/repo fixture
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

for selector in \
  owner/repo '.'/repo github.com/owner/repo GITHUB.COM/owner/repo \
  https://github.com/owner/repo.git https://github.com:443/owner/repo \
  https://user@github.com//owner/repo/ git://github.com/owner/repo \
  git+https://github.com/owner/repo git@github.com:owner/repo.git \
  ssh://git@github.com:22/owner/repo git+ssh://git@github.com/owner/repo; do
  pass issue list --repo "$selector"
  pass issue list "--repo=$selector"
  pass issue list -R "$selector"
  pass pr view "-wR$selector" 1
done
pass pr view -wR=github.com/owner/repo 1
pass pr view HTTPS://github.com/owner/repo/pull/1
pass pr diff https://github.com/owner/repo/pull/1
pass pr lock 12
pass pr create --title x --body 'see flake.nix:12 and https://claude.com/claude-code'
pass issue -R github.com/owner/repo list
pass repo view -- github.com/owner/repo
pass repo clone https://github.com/owner/repo/pull/1
pass repo fork github.com/owner/repo --clone=false
pass config get -h github.com git_protocol
pass config list -hgithub.com
pass config list --host=github.com
pass at trusted-root --hostname github.com
pass at trusted-root --tuf-url https://github.com/tuf
pass cache delete 'build cache'
pass attestation verify './my file.bin' --repo owner/repo
pass attestation verify file:///tmp/a%20b --repo owner/repo
pass attestation verify oci://github.com/sample/image:tag --repo owner/repo
pass attestation download 'dist/linux/my file.bin' --repo owner/repo
pass search issues --repo owner/repo,github.com/other/repo fixture
pass search repos 'https://other.example/owner/repo'
pass agent-task create 'Read https://other.example/issue for context'
pass workflow view 'CI checks'
pass release upload v1 'build output.tar.gz'
pass repo autolink create ISSUE- 'https://other.example/issue/<num>'
pass issue create --body $'See https://github.com/owner/repo and https://other.example/issue\n--repo=tenant.ghe.com/owner/repo'
pass issue create --body '--repo=tenant.ghe.com/owner/repo' --title 'https://outside.example/title'
pass pr create -t '--hostname=tenant.ghe.com' -bhttps://other.example/pr
pass issue close 1 --comment=-htenant.ghe.com
pass repo create -h https://other.example/homepage owner/repo
printf '%s\n' 'https://other.example/issue' '--repo=tenant.ghe.com/owner/repo' > body.md
pass pr create --title 'See https://other.example/title' --body-file body.md
pass api --raw-field='note=https://other.example/' user
echo 'Selectors follow the pinned parser and free-text values preserve argv'

git_fill
[[ $(cat stdout) == "$expected" && $(cat calls) == 'auth git-credential get' && ! -e mock-error ]]
"$real_launcher" auth git-credential get <<< "$request" > stdout
[[ $(cat stdout) == "$expected" ]]
[[ $("$real_launcher" config get git_protocol) == https ]]
[[ $("$real_launcher" config get -h github.com git_protocol) == https ]]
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
