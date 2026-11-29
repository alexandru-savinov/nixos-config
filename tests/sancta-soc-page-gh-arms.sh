#!/usr/bin/env bash
# Usage: bash tests/sancta-soc-page-gh-arms.sh <wrapper> <real gh>
set -euo pipefail

wrapper=$1
export REAL_GH=$2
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
printf '%s\n' "$@" > "$CALL_LOG"
[[ $GH_PAGER == cat && $PAGER == cat && $GH_NO_UPDATE_NOTIFIER == 1 ]]
[[ $GH_HOST == github.com && $GH_CONFIG_DIR == "$EXPECT_CONFIG" ]]
[[ ! -v GH_DEBUG && ! -v DEBUG && ! -v GH_TOKEN && ! -v GITHUB_TOKEN ]]
[[ ! -v GH_ENTERPRISE_TOKEN && ! -v GITHUB_ENTERPRISE_TOKEN ]]
# Read the synthetic credential through the real CLI's config parser, offline.
[[ $("$REAL_GH" auth token --hostname github.com) == soc_fixture_token ]]
STUB
chmod +x "$work/gh"
export GH_PAGER=fixture-pager PAGER=fixture-pager GH_NO_UPDATE_NOTIFIER=0
export GH_DEBUG=api DEBUG=1 GH_CONFIG_DIR="$work/ambient-config" GH_HOST=example.invalid
export GH_TOKEN=ambient GITHUB_TOKEN=ambient GH_ENTERPRISE_TOKEN=ambient GITHUB_ENTERPRISE_TOKEN=ambient

invoke() {
  bash "$wrapper" "$work/gh" "$credential" "$EXPECT_CONFIG" "$@"
}

refused() {
  local expected=$1 status=0
  shift
  rm -f -- "$CALL_LOG"
  invoke "$@" > "$work/stdout" 2> "$work/stderr" || status=$?
  if [[ $status != 2 || -e $CALL_LOG || -s $work/stdout ]] ||
    ! grep -Fq -- "$expected" "$work/stderr"; then
    echo "FAIL: expected refusal for ${*:-empty command}" >&2
    exit 1
  fi
}

credential="$work/credential"
invoke api 'repos/owner/repo/code-scanning/alerts?state=open' --paginate --jq '.[].number'
printf '%s\n' api --method GET 'repos/owner/repo/code-scanning/alerts?state=open' --paginate --jq '.[].number' > "$work/expected"
cmp "$work/expected" "$CALL_LOG"

for method in '-X GET' '-XGET' '-X=GET' '--method GET' '--method=GET'; do
  read -r -a flags <<< "$method"
  invoke api repos/owner/repo -f state=open "${flags[@]}"
  printf '%s\n' api --method GET repos/owner/repo -f state=open "${flags[@]}" > "$work/expected"
  cmp "$work/expected" "$CALL_LOG"
done
invoke api repos/owner/repo -F per_page=2
printf '%s\n' api --method GET repos/owner/repo -F per_page=2 > "$work/expected"
cmp "$work/expected" "$CALL_LOG"

# The invalid commands are refused even when no credential exists.
credential="$work/missing"
policy='only read-only gh api requests are allowed'
refused "$policy"
refused "$policy" auth token
refused "$policy" auth login
refused "$policy" pr list
refused "$policy" --help
refused "$policy" api repos/owner/repo -X POST
refused "$policy" api repos/owner/repo -XDELETE
refused "$policy" api repos/owner/repo -X=PATCH
refused "$policy" api repos/owner/repo --method PUT
refused "$policy" api repos/owner/repo --method=DELETE
refused "$policy" api repos/owner/repo --method POST -X GET
refused "$policy" api repos/owner/repo -iXPOST
refused "$policy" api repos/owner/repo --method
refused "$policy" api repos/owner/repo --input -
refused "$policy" api repos/owner/repo --verbose
refused "$policy" api repos/owner/repo --hostname example.invalid

invalid='GitHub credential is missing, unreadable, or invalid'
refused "$invalid" api repos/owner/repo
credential="$work/credential"
: > "$credential"
refused "$invalid" api repos/owner/repo
printf '%s\n' 'invalid token' > "$credential"
refused "$invalid" api repos/owner/repo
echo 'sancta-soc-page gh: all arms passed'
