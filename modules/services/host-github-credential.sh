#!/usr/bin/env bash
set -euo pipefail

# Keep validation ASCII while leaving the caller's LANG available to gh.
LC_ALL=C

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

require_github_host() {
  local host=${1,,}
  [[ $host == github.com ]] || fail 'the managed gh requires github.com'
}

check_repo_host() {
  # gh also accepts [HOST/]OWNER/REPO with an undotted hostname.
  local repo=${1-}
  local hosted_repo='^([^/[:space:]]+)/[^/[:space:]]+/[^/[:space:]]+$'
  if [[ $repo =~ $hosted_repo ]]; then
    require_github_host "${BASH_REMATCH[1]}"
  fi
}

check_hosts() {
  local arg value authority
  local url='[[:alpha:]][[:alnum:]+.-]*://([^/?#[:space:]<>]*)|(^|[[:space:]=(<])//([^/?#[:space:]<>]+)'
  local scp='(^|[[:space:]=(<])[[:alnum:]_.+-]+@([^/:[:space:]]+):'
  local bare='(^|[[:space:]=(<])([[:alnum:]][[:alnum:]-]*([.][[:alnum:]-]+)+|localhost)[/:][^[:space:]/]'
  local short_repo='^-[a-zA-QS-Z]*R=?(.*)$'
  while (( $# )); do
    arg=$1
    value=$arg
    # Check URLs in flag values and text as well as standalone URL arguments.
    while [[ $value =~ $url ]]; do
      authority=${BASH_REMATCH[1]:-${BASH_REMATCH[3]}}
      authority=${authority##*@}
      require_github_host "${authority%%:*}"
      value=x${value#*"${BASH_REMATCH[0]}"}
    done
    value=$arg
    while [[ $value =~ $scp ]]; do
      require_github_host "${BASH_REMATCH[2]}"
      value=x${value#*"${BASH_REMATCH[0]}"}
    done
    value=$arg
    while [[ $value =~ $bare ]]; do
      require_github_host "${BASH_REMATCH[2]}"
      value=x${value#*"${BASH_REMATCH[0]}"}
    done
    case $arg in
      --hostname|--host) require_github_host "${2-}" ;;
      --hostname=*|--host=*) require_github_host "${arg#*=}" ;;
      --repo|-R) check_repo_host "${2-}" ;;
      --repo=*|-R=*) check_repo_host "${arg#*=}" ;;
      -*)
        if [[ $arg =~ $short_repo ]]; then
          check_repo_host "${BASH_REMATCH[1]:-${2-}}"
        fi
        ;;
    esac
    shift
  done
}

find_command() {
  # Cobra skips flag values while looking for a command. Only --help and
  # the root --version have implicit values at the levels checked here.
  local level=$1
  shift
  command_index=1
  while (( $# )); do
    case $1 in
      --)
        if [[ $level == repo-target ]]; then
          ((command_index += 1))
        else
          command_index=$((command_index + $#))
        fi
        return
        ;;
      --help|--*=*|'') ;;
      --*|-?)
        if [[ $level == root && $1 == --version ||
              $level == repo-target && ( $1 == --web || $1 == -w || $1 == --no-upstream ) ]]; then
          :
        elif (( $# > 1 )); then
          shift
          ((command_index += 1))
        fi
        ;;
      -*) ;;
      *) return ;;
    esac
    shift
    ((command_index += 1))
  done
}

check_clone_options() {
  # gh forwards arguments after -- directly to Git. Keep ordinary clone
  # options, and reject overrides that select a program, template or config.
  local option
  for option; do
    [[ $option == -- ]] && break
    shift
  done
  if (( $# )); then shift; fi
  for option; do
    option=${option%%=*}
    if [[ $option =~ ^-[vqnls46]*[cu] ||
          ( $option == --?* && ( --config == "$option"* ||
             --template == "$option"* || --upload-pack == "$option"* ) ) ]]; then
      fail 'Git clone program, template and config overrides are disabled'
    fi
  done
}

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
  check_hosts "$@"
  find_command root "$@"
  set -- "${@:command_index}"
  case ${1-} in
    api)
      [[ ${args[0]} == api ]] || fail 'put API options after gh api'
      check_api_args "${@:2}"
      ;;
    auth)
      [[ ${args[0]} == auth && ${2-} == status ]] ||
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
    extension|extensions|ext|alias|codespace|cs|gpg-key|ssh-key|secret|variable|browse)
      fail 'this gh command is disabled for the managed account'
      ;;
    config|repo|gist)
      group=$1
      find_command group "${@:2}"
      set -- "${@:$((command_index + 1))}"
      case $group:${1-} in
        config:set) fail 'gh config set is disabled for the managed account' ;;
        repo:clone|gist:clone) check_clone_options "${@:2}" ;;
      esac
      case $group:${1-} in
        repo:archive|repo:clone|repo:delete|repo:edit|repo:fork|repo:set-default|repo:sync|repo:unarchive|repo:view)
          find_command repo-target "${@:2}"
          check_repo_host "${@:$((command_index + 1)):1}"
          ;;
      esac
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
