#!/usr/bin/env -S bash -p
set +x
set -euo pipefail

gh=$1
credential=$2
gh_config=$3
shift 3

refuse() {
  echo 'soc-page: only approved read-only GitHub requests are allowed' >&2
  exit 2
}

LC_ALL=C
repo='[A-Za-z0-9._-]+/[A-Za-z0-9._-]+'
per_page='per_page=[1-9][0-9]*'
ref='ref=[A-Za-z0-9._/-]+'
api_routes=(
  "repos/$repo"
  "repos/$repo/code-scanning/alerts(\?($per_page(&state=open)?|state=open(&$per_page)?))?"
  "repos/$repo/contents/\.github/workflows(\?$ref)?"
  "repos/$repo/contents/\.github/dependabot\.yml(\?$ref)?"
  "repos/$repo/actions/workflows"
  "repos/$repo/actions/runs(\?$per_page)?"
)

check_api_endpoint() {
  local endpoint path route
  case $1 in
    https://api.github.com/*) endpoint=${1#https://api.github.com/} ;;
    *) endpoint=${1#/} ;;
  esac
  path=/${endpoint%%\?*}/
  [[ $path != */./* && $path != */../* ]] || refuse
  for route in "${api_routes[@]}"; do
    [[ $endpoint =~ ^${route}$ ]] && return 0
  done
  refuse
}

# Validate the generator's command forms before reading the credential.
case ${1-} in
  api)
    shift
    args=(api --method GET "$@")
    endpoint=
    paginate=0
    slurp=0
    while (( $# )); do
      case $1 in
        --paginate) paginate=1 ;;
        --slurp) slurp=1 ;;
        -*) refuse ;;
        *)
          [[ -z $endpoint ]] || refuse
          check_api_endpoint "$1"
          endpoint=$1
          ;;
      esac
      shift
    done
    [[ -n $endpoint ]] && (( ! slurp || paginate )) || refuse
    ;;
  pr)
    # The sole GraphQL exception. gh sends a read-only query by POST.
    shift
    # Bounded to GraphQL Int: an overflowing number makes gh fall back to a
    # branch lookup, which is outside this exception.
    [[ $# == 6 && $1 == view && $2 =~ ^[1-9][0-9]{0,8}$ &&
      $3 == -R && $4 =~ ^${repo}$ && /$4/ != */./* && /$4/ != */../* &&
      $5 == --json && $6 == state,isDraft,mergeStateStatus,mergedAt,statusCheckRollup ]] || refuse
    args=(pr "$@")
    ;;
  *) refuse ;;
esac

# Never inherit an exported `token` into the credential variable.
unset token
declare +x token
if ! token=$(<"$credential") ||
  [[ -z $token || $token == *[[:space:]]* ]]; then
  echo 'soc-page: GitHub credential is missing, unreadable, or invalid' >&2
  exit 2
fi

unset GH_DEBUG DEBUG GODEBUG GOTRACEBACK
unset HTTPS_PROXY HTTP_PROXY ALL_PROXY NO_PROXY https_proxy http_proxy all_proxy no_proxy
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
export GH_CONFIG_DIR="$gh_config" GH_HOST=github.com
export GH_PAGER=cat PAGER=cat GH_NO_UPDATE_NOTIFIER=1
# Telemetry off: gh would otherwise spawn an upload process with this environment.
export GH_TELEMETRY=0

# hosts.yml points to this pipe in gh's process. Keep the token out of argv,
# credential files created by gh, and the crash environment systemd journals.
exec "$gh" "${args[@]}" 3< <(
  printf "github.com:\n  oauth_token: '%s'\n" "${token//\'/\'\'}"
)
