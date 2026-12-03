#!/usr/bin/env bash
set +x +a
set -euo pipefail

gh=$1
id_bin=$2
account=$3
credential=$4
shift 4

operation=
if [[ ${1-} == auth && ${2-} == git-credential ]]; then
  operation=${3-}
fi

fail() {
  printf 'host-github-credential: %s\n' "$1" >&2
  # Git otherwise continues to later helpers or prompts after a failed get.
  if [[ $operation == get ]]; then
    printf 'quit=true\n\n'
  fi
  exit 1
}

if (( EUID == 0 )) || [[ $EUID != "$("$id_bin" -u -- "$account")" ]]; then
  fail 'run the managed gh as the configured account'
fi

if [[ $operation == get ]]; then
  protocol=
  host=
  request=$'protocol=https\nhost=github.com\n'
  while IFS= read -r line && [[ -n $line ]]; do
    case $line in
      protocol=*) protocol=${line#protocol=} ;;
      host=*) host=${line#host=} ;;
      username=*|capability\[\]=*) request+="$line"$'\n' ;;
    esac
  done
  [[ $protocol == https && $host == github.com ]] || fail 'the Git helper requires https://github.com'
fi

github_repo() {
  # gh accepts OWNER/REPO, HOST/OWNER/REPO, and GitHub repository URLs.
  local repo=${1#https://github.com/}
  repo=${repo#github.com/}
  [[ $repo =~ ^[^/:]+/[^/:]+$ ]] || fail 'the managed gh requires a github.com repository'
}

if [[ -z $operation ]]; then
  if [[ -n ${GH_REPO-} ]]; then
    github_repo "$GH_REPO"
  fi
  expect=
  for arg in "$@"; do
    case $expect in
      host) [[ $arg == github.com ]] || fail 'the managed gh requires github.com' ;;
      repo) github_repo "$arg" ;;
    esac
    if [[ -n $expect ]]; then
      expect=
      continue
    fi
    case $arg in
      --hostname) expect=host ;;
      --hostname=github.com) ;;
      --hostname=*) fail 'the managed gh requires github.com' ;;
      -R|--repo) expect=repo ;;
      -R=*|--repo=*) github_repo "${arg#*=}" ;;
      -R?*) github_repo "${arg#-R}" ;;
      --) break ;;
    esac
  done
fi

unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
unset GH_DEBUG DEBUG GODEBUG GOTRACEBACK
if [[ ! -f $credential ]] || ! GH_TOKEN=$(<"$credential") ||
  [[ -z $GH_TOKEN || $GH_TOKEN == *[[:space:]]* ]]; then
  fail "credential file is missing, unreadable, or invalid: $credential"
fi
export GH_TOKEN GH_HOST=github.com

if [[ $operation == get ]]; then
  exec "$gh" "$@" <<< "$request"
fi
exec "$gh" "$@"
