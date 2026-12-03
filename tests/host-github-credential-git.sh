#!/usr/bin/env bash
set -euo pipefail

# Record what the actual Git subprocess receives. Never log token values.
touch git-token-vars
for name in GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN; do
  if [[ -v $name ]]; then
    printf '%s\n' "$name" >> git-token-vars
  fi
done
printf '%s\n' "$@" >> git-args

git_options=()
while [[ ${1-} == -c ]]; do
  git_options+=("$1" "$2")
  shift 2
done

case $1 in
  version|checkout) ;;
  clone|fetch)
    # Run Git's actual credential protocol with the options passed by gh.
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
      "$FIXTURE_GIT" "${git_options[@]}" credential fill > "credential-$1" \
      <<< $'protocol=https\nhost=github.com\n'
    ;;
  *) exit 98 ;;
esac
