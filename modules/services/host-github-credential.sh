#!/usr/bin/env bash
set -euo pipefail

# Keep validation ASCII while leaving the caller's LANG available to gh.
LC_ALL=C

gh=$1
validator=$2
id_bin=$3
account=$4
credential=$5
shift 5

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

if (( EUID == 0 )) || ! uid=$("$id_bin" -u -- "$account") || [[ $EUID != "$uid" ]]; then
  fail 'run the managed gh as the configured account'
fi

if [[ ${1-} == auth && ${2-} == git-credential ]]; then
  [[ $# == 3 ]] || fail 'the Git helper takes exactly one operation'
  case $operation in
    store|erase) exit 0 ;;
    get) ;;
    *) fail 'unsupported Git credential operation' ;;
  esac

  protocol=
  host=
  while { IFS= read -r line || [[ -n $line ]]; } && [[ -n $line ]]; do
    case $line in
      protocol=*) protocol=${line#protocol=} ;;
      host=*) host=${line#host=} ;;
      url=*) fail 'the Git helper requires separate protocol and host fields' ;;
    esac
  done
  [[ $protocol == https && $host == github.com ]] || fail 'the Git helper requires https://github.com'
fi

check_api_args() {
  # Pass only canonical arguments to gh. Absolute URLs, repository
  # placeholders, and flags that read files, run formatting code, or
  # alter request headers are outside this interface.
  local endpoint=
  local path_pattern='^/?[a-zA-Z0-9_-]+([/?][a-zA-Z0-9_./?&%=+~-]*)?$'
  local method_pattern='^(GET|HEAD|POST|PUT|PATCH|DELETE)$'
  args=(api)
  while (( $# )); do
    case $1 in
      -h|--hostname)
        [[ ${2-} == github.com ]] || fail 'the managed gh requires github.com'
        shift
        ;;
      -hgithub.com|-h=github.com|--hostname=github.com) ;;
      -h?*|--hostname=*) fail 'the managed gh requires github.com' ;;
      -i|--include|--silent) args+=("$1") ;;
      -X|--method)
        [[ ${2-} =~ $method_pattern ]] || fail 'unsupported API method'
        args+=("--method=$2")
        shift
        ;;
      --method=*)
        [[ ${1#*=} =~ $method_pattern ]] || fail 'unsupported API method'
        args+=("$1")
        ;;
      -f|--raw-field)
        [[ ${2-} == ?*=* ]] || fail 'an API raw field requires key=value'
        args+=("--raw-field=$2")
        shift
        ;;
      --raw-field=*)
        [[ ${1#*=} == ?*=* ]] || fail 'an API raw field requires key=value'
        args+=("$1")
        ;;
      --input)
        [[ ${2-} == - ]] || fail 'API input must come from stdin'
        args+=(--input=-)
        shift
        ;;
      --input=-) args+=("$1") ;;
      -*) fail 'unsupported argument to the managed gh api' ;;
      *)
        [[ -z $endpoint && $1 =~ $path_pattern ]] || fail 'the managed gh requires one relative GitHub API endpoint'
        endpoint=$1
        ;;
    esac
    shift
  done
  [[ -n $endpoint ]] || fail 'the managed gh requires a GitHub API endpoint'
  args+=("$endpoint")
}

if [[ $operation != get ]]; then
  args=("$@")
  case ${1-} in
    api) check_api_args "${@:2}" ;;
    auth)
      [[ ${2-} == status ]] ||
        fail 'the managed gh allows only masked auth status and the Git credential protocol'
      shift 2
      case $# in
        0) ;;
        1)
          case $1 in
            --hostname=github.com|-hgithub.com|-h=github.com) ;;
            *) fail 'the managed gh allows only masked auth status for github.com' ;;
          esac
          ;;
        2) [[ ( $1 == --hostname || $1 == -h ) && $2 == github.com ]] ||
             fail 'the managed gh allows only masked auth status for github.com' ;;
        *) fail 'the managed gh allows only masked auth status for github.com' ;;
      esac
      args=(auth status --hostname github.com)
      ;;
    *)
      validated_group=$(HOST_GITHUB_CREDENTIAL_VALIDATE=1 "$validator" "$@")
      if [[ $validated_group == config ]]; then
        # Config commands run without loading or inheriting any token.
        unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
        exec "$gh" "${args[@]}"
      fi
      ;;
  esac
fi

token=
# A successful read with this delimiter means the file contained a NUL.
if [[ ! -f $credential || ! -r $credential ]] || IFS= read -r -d '' token < "$credential"; then
  fail 'credential file is missing, unreadable, or invalid'
fi
token=${token%$'\n'}
[[ $token =~ ^[a-zA-Z0-9_-]+$ ]] || fail 'credential file is missing, unreadable, or invalid'

if [[ $operation == get ]]; then
  request=$'protocol=https\nhost=github.com\n'
  if ! response=$(
    GH_TOKEN=$token "$gh" auth git-credential get <<< "$request" 2>/dev/null |
      {
        # Reject embedded NULs before command substitution can discard them.
        if IFS= read -r -d '' output; then exit 1; fi
        printf '%s' "$output"
      }
  ); then
    fail 'GitHub CLI credential lookup failed'
  fi
  # The pinned gh uses x-access-token for credentials from GH_TOKEN.
  expected=$'protocol=https\nhost=github.com\nusername=x-access-token\npassword='"$token"
  [[ $response == "$expected" ]] || fail 'GitHub CLI returned an invalid Git credential'
  printf '%s\n\n' "$response"
  exit 0
fi

GH_TOKEN=$token exec "$gh" "${args[@]}"
