#!/usr/bin/env bash
set +x
set -euo pipefail

gh=$1
shift
if [[ -z ${CREDENTIALS_DIRECTORY:-} ]] ||
  ! token=$(<"$CREDENTIALS_DIRECTORY/github-token") ||
  [[ -z $token || $token == *[[:space:]]* ]]; then
  echo 'soc-page: GitHub credential is missing, unreadable, or invalid' >&2
  exit 2
fi

# Use the unit's read-only credential directory as gh's config root.
unset GH_CONFIG_DIR GH_DEBUG DEBUG GITHUB_TOKEN
export GH_CONFIG_DIR="$CREDENTIALS_DIRECTORY" GH_HOST=github.com GH_TOKEN="$token"
exec "$gh" "$@"
