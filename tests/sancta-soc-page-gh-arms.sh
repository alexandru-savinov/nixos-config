#!/usr/bin/env bash
# Usage: bash tests/sancta-soc-page-gh-arms.sh <wrapper> <real gh> [fixture.jsonl]
set -euo pipefail

wrapper=$1
export REAL_GH=$2
fixture=${3:-$(dirname "$0")/fixtures/sancta-soc-page-gh-calls.jsonl}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export CALL_LOG="$work/calls"
export EXPECT_CONFIG="$work/gh-config"
mkdir "$EXPECT_CONFIG"
printf '%s\n' 'version: 1' > "$EXPECT_CONFIG/config.yml"
ln -s /dev/fd/3 "$EXPECT_CONFIG/hosts.yml"
printf '%s\n' 'soc_fixture_token' > "$work/credential"

printf '#!%s\n' "$BASH" > "$work/gh"
cat >> "$work/gh" <<'STUB'
set -euo pipefail
printf '%s\0' "$@" > "$CALL_LOG"
[[ $GH_PAGER == cat && $PAGER == cat && $GH_NO_UPDATE_NOTIFIER == 1 ]]
[[ $GH_HOST == github.com && $GH_CONFIG_DIR == "$EXPECT_CONFIG" ]]
[[ ! -v GH_DEBUG && ! -v DEBUG && ! -v GH_TOKEN && ! -v GITHUB_TOKEN ]]
[[ ! -v GH_ENTERPRISE_TOKEN && ! -v GITHUB_ENTERPRISE_TOKEN ]]
for name in GODEBUG GOTRACEBACK HTTPS_PROXY HTTP_PROXY ALL_PROXY NO_PROXY \
  https_proxy http_proxy all_proxy no_proxy; do
  if [[ -v $name ]]; then
    echo "FAIL: gh inherited $name" >&2
    exit 1
  fi
done
# Read the synthetic credential through the real CLI's config parser, offline.
[[ $("$REAL_GH" auth token --hostname github.com) == soc_fixture_token ]]
STUB
chmod +x "$work/gh"
export GH_PAGER=fixture-pager PAGER=fixture-pager GH_NO_UPDATE_NOTIFIER=0
export GH_DEBUG=api DEBUG=1 GH_CONFIG_DIR="$work/ambient-config" GH_HOST=example.invalid
export GH_TOKEN=ambient GITHUB_TOKEN=ambient GH_ENTERPRISE_TOKEN=ambient GITHUB_ENTERPRISE_TOKEN=ambient
export GODEBUG=http2debug=2 GOTRACEBACK=crash
export HTTPS_PROXY=http://fixture.invalid HTTP_PROXY=http://fixture.invalid ALL_PROXY=http://fixture.invalid NO_PROXY=fixture.invalid
export https_proxy=$HTTPS_PROXY http_proxy=$HTTP_PROXY all_proxy=$ALL_PROXY no_proxy=$NO_PROXY

invoke() {
  bash "$wrapper" "$work/gh" "$credential" "$EXPECT_CONFIG" "$@"
}

allowed() {
  invoke "$@" || return
  if [[ $1 == api ]]; then
    shift
    set -- api --method GET "$@"
  fi
  printf '%s\0' "$@" | cmp - "$CALL_LOG"
}

refused() {
  local expected=$1 status=0
  shift
  rm -f -- "$CALL_LOG"
  invoke "$@" > "$work/stdout" 2> "$work/stderr" || status=$?
  if [[ $status != 2 || -e $CALL_LOG || -s $work/stdout ]] ||
    ! grep -Fq -- "$expected" "$work/stderr"; then
    printf 'FAIL: expected refusal (%s), got exit %s for' "$expected" "$status" >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
    cat "$work/stderr" >&2
    failed=1
  fi
  return 0
}

credential="$work/credential"
jq -es 'length > 0 and all(.[]; type == "array" and length > 0 and
  all(.[]; type == "string" and index("\u0000") == null))' \
  "$fixture" > /dev/null
count=0
failed=0
while IFS= read -r line || [[ -n $line ]]; do
  ((count += 1))
  jq -j '.[] | ., "\u0000"' <<< "$line" > "$work/argv"
  argv=()
  while IFS= read -r -d '' arg; do
    argv+=("$arg")
  done < "$work/argv"
  if ! allowed "${argv[@]}"; then
    echo "FAIL: fixture line $count was rejected or changed: $line" >&2
    failed=1
  fi
done < "$fixture"
(( failed == 0 )) || exit 1
echo "ok   replayed $count extracted GitHub calls"

allowed api --paginate 'repos/owner/repo/code-scanning/alerts?state=open'
allowed api 'repos/owner/repo/code-scanning/alerts?state=open&per_page=100'
allowed api 'repos/owner/repo/contents/.github/workflows?ref=main'
allowed api repos/owner/repo/contents/.github/dependabot.yml
allowed api /repos/owner/repo/actions/workflows
allowed api 'https://api.github.com/repos/owner/repo/actions/runs?per_page=60'
allowed api repos/owner/repo/actions/runs --slurp --paginate
pr_fields=state,isDraft,mergeStateStatus,mergedAt,statusCheckRollup
allowed pr view 56 -R owner/repo.name --json "$pr_fields"

# The invalid commands are refused even when no credential exists.
credential="$work/missing"
policy='only approved read-only GitHub requests are allowed'
refused "$policy"
refused "$policy" auth token
refused "$policy" auth login
refused "$policy" pr list
refused "$policy" pr merge 12 --repo owner/repo
refused "$policy" pr view 12 -R owner/repo --json "$pr_fields" --web
refused "$policy" pr view 12 -R owner/repo --json "$pr_fields" --jq .
refused "$policy" pr view 12 -R owner/repo --json "$pr_fields" --hostname github.com
refused "$policy" pr view 12 -R owner/repo
refused "$policy" pr view 12 --json "$pr_fields"
refused "$policy" pr view 12 -R owner/repo --json ''
refused "$policy" pr view 12 -R owner/repo --json --web
refused "$policy" pr view 12 -R github.com/owner/repo --json "$pr_fields"
refused "$policy" pr view 12 -R https://github.com/owner/repo --json "$pr_fields"
refused "$policy" pr view https://github.com/owner/repo/pull/12 -R owner/repo --json "$pr_fields"
refused "$policy" pr view main -R owner/repo --json "$pr_fields"
refused "$policy" pr view 01 -R owner/repo --json "$pr_fields"
refused "$policy" pr view 2147483648 -R owner/repo --json "$pr_fields"
refused "$policy" pr view 1234567890 -R owner/repo --json "$pr_fields"
refused "$policy" pr view 12 --repo owner/repo --json "$pr_fields"
refused "$policy" pr view 12 -R owner/repo --json "$pr_fields,number"
refused "$policy" pr view 12 -R owner/.. --json "$pr_fields"
refused "$policy" --help
refused "$policy" api --paginate
refused "$policy" api repos/owner/repo repos/owner/other
refused "$policy" api -- repos/owner/repo
refused "$policy" api repos/owner/repo -X POST
refused "$policy" api repos/owner/repo -XDELETE
refused "$policy" api repos/owner/repo -X=PATCH
refused "$policy" api repos/owner/repo --method PATCH
refused "$policy" api repos/owner/repo --method PUT
refused "$policy" api repos/owner/repo --method=DELETE
refused "$policy" api repos/owner/repo --method POST -X GET
refused "$policy" api repos/owner/repo -iXPOST
refused "$policy" api repos/owner/repo --method
refused "$policy" api repos/owner/repo --method=GET
refused "$policy" api repos/owner/repo --input -
refused "$policy" api repos/owner/repo --verbose
refused "$policy" api repos/owner/repo --cache 1h
refused "$policy" api repos/owner/repo -t '{{.name}}'
refused "$policy" api repos/owner/repo --template '{{.name}}'
refused "$policy" api repos/owner/repo -p nebula
refused "$policy" api repos/owner/repo --preview nebula
refused "$policy" api repos/owner/repo -q '.[].number'
refused "$policy" api repos/owner/repo --jq '.[].number'
refused "$policy" api repos/owner/repo -F per_page=2
refused "$policy" api repos/owner/repo -f state=open
refused "$policy" api repos/owner/repo --field per_page=2
refused "$policy" api repos/owner/repo --raw-field state=open
refused "$policy" api repos/owner/repo -H 'Accept: application/json'
refused "$policy" api repos/owner/repo --header 'Accept: application/json'
refused "$policy" api repos/owner/repo --slurp
refused "$policy" api repos/owner/repo/actions/runs --paginate=true
refused "$policy" api repos/owner/repo/actions/runs --paginate --slurp=true
refused "$policy" api repos/owner/repo --hostname github.com
refused "$policy" api repos/owner/repo --hostname=github.com
refused "$policy" api repos/owner/repo --hostname example.invalid
refused "$policy" api repos/owner/repo --hostname=example.invalid
refused "$policy" api repos/owner/repo --hostname=api.github.com
refused "$policy" api repos/owner/repo --hostname
refused "$policy" api http://api.github.com/repos/owner/repo
refused "$policy" api HTTP://api.github.com/repos/owner/repo
refused "$policy" api https://example.invalid/repos/owner/repo
refused "$policy" api https://github.com/repos/owner/repo
refused "$policy" api https://api.github.com.example.invalid/repos/owner/repo
refused "$policy" api https://api.github.com@example.invalid/repos/owner/repo
refused "$policy" api https://api.github.com:443/repos/owner/repo
refused "$policy" api //api.github.com/repos/owner/repo
refused "$policy" api 'repos/owner/repo?url=http://api.github.com/'
refused "$policy" api 'repos/{owner}/{repo}'
refused "$policy" api repos/owner/..
refused "$policy" api repos/./repo
refused "$policy" api 'repos/owner/repo#fragment'
refused "$policy" api 'repos/owner/repo\suffix'
refused "$policy" api $'repos/owner/repo\x1f'
refused "$policy" api repos/owner/repo/tarball/main
refused "$policy" api repos/owner/repo/zipball/main
refused "$policy" api repos/owner/repo/issues
refused "$policy" api https://api.github.com/rate_limit
refused "$policy" api 'repos/owner/repo/actions/runs?per_page=60&unexpected=1'
refused "$policy" api 'repos/owner/repo/actions/runs?state=open'
refused "$policy" api 'repos/owner/repo/code-scanning/alerts?%73tate=open'
refused "$policy" api 'repos/owner/repo/contents/.github/workflows?ref=main%26unexpected=1'
refused "$policy" api 'repos/owner/repo/contents/.github/dependabot.yml?ref=main&ref=other'
refused "$policy" api graphql
refused "$policy" api /graphql
refused "$policy" api 'https://api.github.com/graphql?query=test'
refused "$policy" api 'https://api.github.com/%67raphql'
refused "$policy" api 'repos/owner/../..%2Fgraphql'
refused "$policy" api user

invalid='GitHub credential is missing, unreadable, or invalid'
refused "$invalid" api repos/owner/repo
refused "$invalid" pr view 12 -R owner/repo --json "$pr_fields"
credential="$work/credential"
: > "$credential"
refused "$invalid" api repos/owner/repo
printf '%s\n' 'invalid token' > "$credential"
refused "$invalid" api repos/owner/repo
(( failed == 0 )) || exit 1
echo 'sancta-soc-page gh: all arms passed'
