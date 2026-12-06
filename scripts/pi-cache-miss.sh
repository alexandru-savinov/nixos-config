#!/run/current-system/sw/bin/bash -p

# Privileged Bash ignores startup files, shell options and function imports.
# The second invocation starts empty and marks itself with a shell-local function.
if [[ "${BASH_SOURCE[0]}" == "$0" ]] &&
  { [[ $- != *p* ]] || ! declare -F pi_cache_clean_start >/dev/null; }; then
  set +x
  exec -c "$BASH" --noprofile --norc -p -c '
    set +x
    unset BASH_XTRACEFD BASH_ENV ENV SHELLOPTS BASHOPTS PS4 CDPATH GLOBIGNORE 2>/dev/null || :
    if compgen -A function >/dev/null; then
      printf "%s\n" "INCOMPLETE: unexpected shell functions"
      exit 2
    fi
    if [[ $1 == x ]]; then export PI_CACHE_KEEP_STDERR=$2; fi
    shift 2
    pi_cache_clean_start() { :; }
    shopt -u sourcepath
    source "$0"
  ' "$0" "${PI_CACHE_KEEP_STDERR+x}" "${PI_CACHE_KEEP_STDERR-}" "$@"
  exit 2
fi

PI_CACHE_PATH=/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/bin:/bin

# Heavy Pi derivations and cheap local assembly steps, matched by store name.
FLAG_RE='^(linux[_-]rpi[^ ]*|linux-config-[0-9][^ ]*|raspberrypi(-wireless)?-firmware[^ ]*|linux-firmware[^ ]*|firmware-nonfree[^ ]*|bluez-firmware[^ ]*|[^ ]*dtbs[^ ]*|device-tree-overlays[^ ]*)$'
SKIP_RE='(-modules|-modules-shrunk|-zstd|\.sh|\.conf)$|^initrd-'
KERNEL_SENTINEL_RE='^linux[_-]rpi[^ ]*-[0-9][^ ]*$'
FIRMWARE_SENTINEL_RE='^raspberrypi-firmware-[0-9][^ ]*$'

usage() {
  printf '%s\n' \
    'Usage: pi-cache-miss.sh [--flake REF]' \
    '                        [--markdown FILE] [--github-output FILE] HOST' \
    'Checks a blank Pi using approved caches from the candidate configuration.' \
    'Exit codes: 0 OK, 1 MISS, 2 INCOMPLETE. Signatures are not verified by a dry run.' \
    'Set PI_CACHE_KEEP_STDERR=FILE to keep the raw Nix stderr (mode 0600) for diagnosis; it is never printed.'
}

# Populate an argv array without rendering it or shell-splitting option values.
# Disable import-from-derivation so evaluation cannot start a build.
build_cmd() {
  local store=$1 attr=$2 substituters=$3 keys=$4
  # Evaluate into the checked store so the planned .drv files exist there.
  BUILD_CMD=(nix build --dry-run --log-format raw --store "$store")
  BUILD_CMD+=(
    --option allow-import-from-derivation false
    --option accept-flake-config false
    --option substitute true
    --option narinfo-cache-positive-ttl 0
    --option narinfo-cache-negative-ttl 0
    --option substituters "$substituters"
    --option trusted-public-keys "$keys"
    -- "$attr"
  )
}

harmless_line() {
  local line=$1
  case "$line" in
    *"ignoring the client-specified setting"*|*"ignoring untrusted substituter"*) return 1 ;;
    'evaluation warning:'*|"warning: Git tree '"*"' is dirty") return 0 ;;
    "warning: Using 'builtins.derivation' to create a derivation named 'options.json' that references the store path '/nix/store/"*"' without a proper context. The resulting derivation will not have a correct store reference, so this is unreliable and may stop working in the future.") return 0 ;;
    *) return 1 ;;
  esac
}

# Parse Nix's human-readable plan. Only the names of validated heavy builds
# are retained. A new output format must fail closed.
classify() {
  local nix_rc=$1
  local line name block=0 next declared=0 count=0 expected=0
  local kernel=false firmware=false
  local -a heavy=()
  local plural='([2-9]|[1-9][0-9]+)'
  local size='[0-9]+(\.[0-9]+)? (B|KiB|MiB|GiB|TiB|PiB|EiB)'
  local fetched="will be fetched \\($size download, $size unpacked\\):"
  local built_header="^these $plural derivations will be built:$"
  local fetch_one="^this path $fetched$"
  local fetch_many="^these $plural paths $fetched$"
  local path_line='^[[:blank:]]+/nix/store/[0-9abcdfghijklmnpqrsvwxyz]{32}-([a-zA-Z0-9+._?=-]+)$'
  # Evaluation copies flake sources into the empty store first;
  # those copies are accepted only before the first plan header.
  local eval_copy="^copying path '/nix/store/[0-9abcdfghijklmnpqrsvwxyz]{32}-[a-zA-Z0-9+._?=-]+' from 'https://[A-Za-z0-9.-]+(/[A-Za-z0-9._/-]*)?'\\.\\.\\.$"

  HEAVY_BUILDS=()
  [[ $nix_rc == 0 ]] || return 2
  while IFS= read -r line || [[ -n $line ]]; do
    if harmless_line "$line"; then
      continue
    elif [[ $block == 0 && $line =~ $eval_copy ]]; then
      continue
    elif [[ $line =~ $path_line ]]; then
      name=${BASH_REMATCH[1]}
      case "$block" in
        1)
          [[ $name == ?*.drv ]] || return 2
          name=${name%.drv}
          if [[ $name =~ $FLAG_RE && ! $name =~ $SKIP_RE ]]; then
            heavy+=("$name")
          fi
          ;;
        2) ;;
        *) return 2 ;;
      esac
      count=$((count + 1))
      if [[ ! $name =~ $SKIP_RE ]]; then
        if [[ $name =~ $KERNEL_SENTINEL_RE ]]; then kernel=true; fi
        if [[ $name =~ $FIRMWARE_SENTINEL_RE ]]; then firmware=true; fi
      fi
      continue
    elif [[ $line == 'this derivation will be built:' ]]; then
      next=1 expected=1
    elif [[ $line =~ $built_header ]]; then
      next=1 expected=${BASH_REMATCH[1]}
    elif [[ $line =~ $fetch_one ]]; then
      next=2 expected=1
    elif [[ $line =~ $fetch_many ]]; then
      next=2 expected=${BASH_REMATCH[1]}
    elif [[ $line == "don't know how to build these paths:" ]]; then
      next=3 expected=0
    else
      return 2
    fi
    [[ $next -gt $block && $count == "$declared" ]] || return 2
    block=$next declared=$expected count=0
  done
  [[ $count == "$declared" ]] || return 2
  if [[ $kernel != true || $firmware != true ]]; then
    return 2
  fi
  if [[ ${#heavy[@]} -gt 0 ]]; then
    HEAVY_BUILDS=("${heavy[@]}")
    return 1
  fi
  return 0
}

settings_warnings_ok() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    case "$line" in
      warning:*|'evaluation warning:'*) harmless_line "$line" || return 1 ;;
    esac
  done
}

trusted_caller() {
  local details=$1 uid user groups config
  local -a trusted=()
  uid=$(id -u) || return 1
  [[ $uid == 0 ]] && return 0
  user=$(id -un) || return 1
  groups=$(id -Gn) || groups=
  config=$(nix config show trusted-users 2>"$details") || return 1
  settings_warnings_ok <"$details" || return 1
  read -r -a trusted <<<"${config#trusted-users = }"
  local entry
  for entry in "${trusted[@]}"; do
    if [[ $entry == "$user" || ( $entry == @* && " $groups " == *" ${entry#@} "* ) ]]; then
      return 0
    fi
  done
  return 1
}

setting_value() {
  jq -ner --arg setting "$1" --slurpfile settings "$2" --args '
    if ($settings | length) == 1 then $settings[0][$setting] else null end
    # NixOS adds "https://cache.nixos.org/" with a trailing slash.
    | if type == "array" and $setting == "substituters" and all(.[]; type == "string")
      then map(sub("/+$"; "")) else . end
    | if type == "array" and all(.[]; . as $entry | any($ARGS.positional[]; . == $entry))
      then reduce .[] as $entry ([]; if index($entry) == null then . + [$entry] else . end)
           | join(" ")
      else error("invalid Nix option list")
      end
  ' "${@:3}"
}

check_plan() {
  local ref=$1 store="$WORK/store"
  local rc=0 settings="$WORK/settings.json" stderr="$WORK/nix.stderr" substituters keys
  # rpi5-full inherits these settings from hosts/rpi5/configuration.nix.
  local -a allowed_substituters=(
    'https://cache.nixos.org'
    'https://nixos-raspberrypi.cachix.org'
  )
  local -a allowed_keys=(
    'cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY='
    'nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI='
  )
  if ! trusted_caller "$stderr"; then
    DETAIL='not root or a trusted Nix user'
    return 2
  fi
  mkdir "$store" "$WORK/settings-store" || { DETAIL="fresh store setup failed (exit $?)"; return 2; }
  nix eval --json --log-format raw --store "$WORK/settings-store" \
    --option allow-import-from-derivation false --option accept-flake-config false \
    --apply 's: { inherit (s) substituters trusted-public-keys; }' \
    -- "$ref.config.nix.settings" </dev/null >"$settings" 2>"$stderr" || rc=$?
  if [[ $rc != 0 ]]; then
    DETAIL="host settings evaluation failed (exit $rc)"
    return 2
  fi
  settings_warnings_ok <"$stderr" || {
    DETAIL='host settings warning check failed (exit 2)'
    return 2
  }
  if substituters=$(setting_value substituters "$settings" "${allowed_substituters[@]}") &&
    keys=$(setting_value trusted-public-keys "$settings" "${allowed_keys[@]}"); then
    build_cmd "$store" "$ref.config.system.build.toplevel" "$substituters" "$keys"
  else
    DETAIL='host cache settings are invalid or not allowlisted'
    return 2
  fi
  "${BUILD_CMD[@]}" </dev/null >/dev/null 2>"$stderr" || rc=$?
  local verdict=0
  classify "$rc" <"$stderr" || verdict=$?
  if [[ $rc != 0 ]]; then
    DETAIL="dry-run failed (exit $rc)"
  elif [[ $verdict == 2 ]]; then
    DETAIL='dry-run classification failed (exit 2)'
  fi
  return "$verdict"
}

path_metadata() {
  stat -Lc '%u %a' -- "$1" 2>/dev/null || stat -Lf '%u %Lp' -- "$1"
}

# Call from a subshell so the checked parent is pinned as the working directory.
private_output_parent() {
  local path=$1 parent=. metadata
  case "$path" in
    /*) parent=${path%/*} ;;
    */*) parent=./${path%/*} ;;
  esac
  output="./${path##*/}"
  [[ $output != ./ ]] || return 2
  cd -P -- "${parent:-/}" >/dev/null || return 2
  metadata=$(path_metadata .) || return 2
  [[ $metadata =~ ^([0-9]+)\ ([0-7]{3,4})$ && ${BASH_REMATCH[1]} == "$EUID" ]] &&
    (( (8#${BASH_REMATCH[2]} & 022) == 0 ))
}

keep_stderr() (
  local output
  private_output_parent "$PI_CACHE_KEEP_STDERR" || return 2
  [[ ! -e $output && ! -L $output ]] || return 2
  if [[ $# == 1 ]]; then
    set -C
    {
      # Verify permissions after creation in case the parent has a default ACL.
      if [[ $(path_metadata "$output") != "$EUID 600" ]]; then
        find "$output" -xdev -type f -delete
        return 2
      fi
      cat -- "$1"
    } >"$output"
  fi
)

write_report() (
  local kind=$1 path=$2 output
  shift 2
  private_output_parent "$path" || return 2
  [[ ! -L $output ]] || return 2
  if [[ -e $output ]]; then
    [[ -f $output && -O $output ]] || return 2
  fi
  case "$kind" in
    markdown) printf '### %s\n' "$1" >"$output" ;;
    github) printf 'miss=%s\nfailed=%s\n' "$1" "$2" >>"$output" ;;
  esac
)

report() {
  local rc=$1 headline=$2 markdown=$3 github=$4
  local verdict miss=false failed=false body name
  case "$rc" in
    0) verdict=OK ;;
    1) verdict=MISS miss=true ;;
    *) verdict=INCOMPLETE failed=true ;;
  esac
  body="$verdict $headline"$'\n\n'
  if [[ -n $DETAIL ]]; then body+="pi-cache-miss: $DETAIL"$'\n\n'; fi
  if [[ $rc == 1 ]]; then
    body+='Heavy builds:'$'\n'
    for name in "${HEAVY_BUILDS[@]}"; do body+="- $name"$'\n'; done
    body+=$'\n'
  fi
  body+='Known limit: signatures are not verified by a dry run.'
  printf '%s\n' "$body"
  if [[ -n $markdown ]]; then
    write_report markdown "$markdown" "$body" || {
      printf 'INCOMPLETE: Markdown output failed (exit %s)\n' "$?"
      failed=true rc=2
    }
  fi
  if [[ -n $github ]]; then
    write_report github "$github" "$miss" "$failed" || {
      printf 'INCOMPLETE: GitHub output failed (exit %s)\n' "$?"
      rc=2
    }
  fi
  return "$rc"
}

cleanup() {
  # Nix makes source directories in the fresh store read-only.
  find "$WORK" -xdev -type d ! -perm -0200 -exec chmod u+w {} + 2>/dev/null
  find "$WORK" -xdev -delete 2>/dev/null
}

main() (
  local flake=. markdown= github=
  local host= headline rc=0 WORK DETAIL=
  export PATH="$PI_CACHE_PATH" HOME=/var/empty LC_ALL=C
  unset TMPDIR CDPATH
  umask 077
  if [[ $# == 1 && ( $1 == -h || $1 == --help ) ]]; then usage; return 0; fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --flake|--markdown|--github-output)
        if [[ $# -lt 2 || -z $2 ]]; then usage; return 2; fi
        if [[ $2 == -* ]]; then printf '%s\n' 'INCOMPLETE: unsupported arguments'; return 2; fi
        case "$1" in
          --flake) flake=$2 ;;
          --markdown) markdown=$2 ;;
          --github-output) github=$2 ;;
        esac
        shift
        ;;
      -*) printf '%s\n' 'INCOMPLETE: unsupported arguments'; return 2 ;;
      *) [[ -z $host ]] || { usage; return 2; }; host=$1 ;;
    esac
    shift
  done
  if [[ ! $host =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
    usage
    return 2
  fi
  headline="(fresh: blank Pi from caches) for $host"
  if [[ ${PI_CACHE_KEEP_STDERR+x} ]] && ! keep_stderr; then
    DETAIL='unsafe or existing stderr output path'
    rc=2
  elif ! WORK=$(mktemp -d /tmp/pi-cache-miss.XXXXXXXX) ||
    [[ ! -d $WORK || -L $WORK || $(path_metadata "$WORK") != "$EUID 700" ]]; then
    DETAIL='private temporary directory setup failed'
    rc=2
  else
    trap cleanup EXIT
    trap 'exit 2' HUP INT TERM
    export XDG_CACHE_HOME="$WORK/cache"
    check_plan "$flake#nixosConfigurations.$host" || rc=$?
    if [[ ${PI_CACHE_KEEP_STDERR+x} && -s $WORK/nix.stderr ]]; then
      if keep_stderr "$WORK/nix.stderr"; then
        printf 'pi-cache-miss: raw Nix stderr kept at %s (not printed)\n' "$PI_CACHE_KEEP_STDERR"
      else
        DETAIL='stderr output failed'
        rc=2
      fi
    fi
  fi
  report "$rc" "$headline" "$markdown" "$github"
) 2>/dev/null

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
