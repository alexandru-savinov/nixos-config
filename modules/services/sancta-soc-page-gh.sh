#!/usr/bin/env bash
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
          case $1 in
            *'{'*|*'}'*|*'#'*|*\\*|*[[:space:][:cntrl:]]*) refuse ;;
          esac
          path=${1%%\?*}
          case $path in
            https://api.github.com/*) path=${path#https://api.github.com} ;;
            repos/?*|/repos/?*)
              # gh treats any argument containing :// as an absolute URL.
              [[ $1 != *://* ]] || refuse
              path=/${path#/}
              ;;
            *) refuse ;;
          esac
          # Check for alternate spellings of GraphQL or traversal in the path.
          path=${path,,}
          path=${path//%2e/.}
          path=${path//%2f/\/}
          route=${path#/}
          [[ ${route%%/*} != *%* ]] || refuse
          case $path in
            /graphql|/graphql/*|*/./*|*/../*|*/.|*/..|*//*|*%5c*) refuse ;;
          esac
          endpoint=$1
          ;;
      esac
      shift
    done
    [[ -n $endpoint ]] && (( ! slurp || paginate )) || refuse
    ;;
  pr)
    shift
    [[ $# == 6 && $1 == view && $2 =~ ^[1-9][0-9]*$ &&
      ( $3 == --repo || $3 == -R ) && $4 =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ &&
      $5 == --json && $6 =~ ^[A-Za-z][A-Za-z0-9]*(,[A-Za-z][A-Za-z0-9]*)*$ ]] || refuse
    args=(pr "$@")
    ;;
  *) refuse ;;
esac

if ! token=$(<"$credential") ||
  [[ -z $token || $token == *[[:space:]]* ]]; then
  echo 'soc-page: GitHub credential is missing, unreadable, or invalid' >&2
  exit 2
fi

unset GH_DEBUG DEBUG GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
export GH_CONFIG_DIR="$gh_config" GH_HOST=github.com
export GH_PAGER=cat PAGER=cat GH_NO_UPDATE_NOTIFIER=1

# hosts.yml points to this pipe in gh's process. Keep the token out of argv,
# credential files created by gh, and the crash environment systemd journals.
exec "$gh" "${args[@]}" 3< <(
  printf "github.com:\n  oauth_token: '%s'\n" "${token//\'/\'\'}"
)
