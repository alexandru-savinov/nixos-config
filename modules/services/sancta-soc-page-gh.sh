#!/usr/bin/env bash
set +x
set -euo pipefail

gh=$1
credential=$2
gh_config=$3
shift 3

refuse() {
  echo 'soc-page: only read-only gh api requests are allowed' >&2
  exit 2
}

[[ ${1-} == api ]] || refuse
shift
args=("$@")
# Validate the known flag forms before reading the credential. In particular,
# pflag accepts attached short values and clusters, so refuse unknown forms.
while (( $# )); do
  case $1 in
    -X|--method)
      [[ ${2-} == GET ]] || refuse
      shift
      ;;
    -XGET|-X=GET|--method=GET) ;;
    --header|--preview|--field|--raw-field|--jq|--template|-H|-p|-F|-f|-q|-t)
      (( $# >= 2 )) || refuse
      shift
      ;;
    --header=*|--preview=*|--field=*|--raw-field=*|--jq=*|--template=*|-H?*|-p?*|-F?*|-f?*|-q?*|-t?*) ;;
    --paginate|--slurp|--silent|--include|-i) ;;
    --) break ;;
    -*) refuse ;;
  esac
  shift
done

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
# Supplying GET explicitly also prevents fields from implying POST in gh.
exec "$gh" api --method GET "${args[@]}" 3< <(
  printf "github.com:\n  oauth_token: '%s'\n" "${token//\'/\'\'}"
)
