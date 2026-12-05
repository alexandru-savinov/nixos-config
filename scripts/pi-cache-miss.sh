#!/usr/bin/env bash

# Heavy Pi derivations and cheap local assembly steps, matched by store name.
FLAG_RE='^(linux[_-]rpi[^ ]*|linux-config-[0-9][^ ]*|raspberrypi(-wireless)?-firmware[^ ]*|linux-firmware[^ ]*|firmware-nonfree[^ ]*|bluez-firmware[^ ]*|[^ ]*dtbs[^ ]*|device-tree-overlays[^ ]*)$'
SKIP_RE='(-modules|-modules-shrunk|-zstd|\.sh|\.conf)$|^initrd-'
KERNEL_SENTINEL_RE='^linux[_-]rpi[^ ]*-[0-9][^ ]*$'
FIRMWARE_SENTINEL_RE='^raspberrypi-firmware-[0-9][^ ]*$'

usage() {
  printf '%s\n' \
    'Usage: pi-cache-miss.sh [--mode fresh|target] [--flake REF] [--target-store URI]' \
    '                        [--markdown FILE] [--github-output FILE] HOST' \
    'fresh uses an empty store; target defaults to ssh-ng://root@rpi5.' \
    'Exit codes: 0 OK, 1 MISS, 2 INCOMPLETE. Signatures are not verified by a dry run.' \
    'Set PI_CACHE_KEEP_STDERR=FILE to keep the raw Nix stderr (mode 0600) for diagnosis; it is never printed.'
}

# Populate an argv array without rendering it or shell-splitting option values.
# Disable import-from-derivation so evaluation cannot start a build.
build_cmd() {
  local store=$1 attr=$2 substituters=$3 keys=$4
  # Evaluate into the checked store too, so the planned .drv files exist
  # there. With a separate eval store a remote store cannot see them and the
  # dry run lists them as unknown paths.
  BUILD_CMD=(nix build --dry-run --log-format raw --store "$store")
  BUILD_CMD+=(
    --option allow-import-from-derivation false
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
  local nix_rc=$1 mode=${2:-fresh}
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
  # In fresh mode evaluation copies flake sources into the empty store first;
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
  if [[ $mode == fresh && ( $kernel != true || $firmware != true ) ]]; then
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
  jq -er --arg setting "$1" '
    .[$setting]
    | if type == "array" and all(.[]; type == "string" and test("^[^[:space:][:cntrl:]]+$"))
      then reduce .[] as $entry ([]; if index($entry) == null then . + [$entry] else . end)
           | join(" ")
      else error("invalid Nix option list")
      end
  ' "$2"
}

check_plan() {
  local mode=$1 store=$2 ref=$3
  local rc=0 settings="$WORK/settings.json" stderr="$WORK/nix.stderr" substituters keys
  if ! trusted_caller "$stderr"; then
    DETAIL='not root or a trusted Nix user'
    return 2
  fi
  if [[ $mode == fresh ]]; then
    store="$WORK/store"
    mkdir "$store" || { DETAIL="fresh store setup failed (exit $?)"; return 2; }
  fi
  nix eval --json --log-format raw --option allow-import-from-derivation false \
    --apply 's: { inherit (s) substituters trusted-public-keys; }' \
    -- "$ref.config.nix.settings" >"$settings" 2>"$stderr" || rc=$?
  if [[ $rc != 0 ]]; then
    DETAIL="host settings evaluation failed (exit $rc)"
    return 2
  fi
  settings_warnings_ok <"$stderr" || {
    DETAIL='host settings warning check failed (exit 2)'
    return 2
  }
  if substituters=$(setting_value substituters "$settings") &&
    keys=$(setting_value trusted-public-keys "$settings"); then
    build_cmd "$store" "$ref.config.system.build.toplevel" "$substituters" "$keys"
  else
    DETAIL="host settings parsing failed (exit $?)"
    return 2
  fi
  "${BUILD_CMD[@]}" </dev/null >/dev/null 2>"$stderr" || rc=$?
  local verdict=0
  classify "$rc" "$mode" <"$stderr" || verdict=$?
  if [[ $rc != 0 ]]; then
    DETAIL="dry-run failed (exit $rc)"
  elif [[ $verdict == 2 ]]; then
    DETAIL='dry-run classification failed (exit 2)'
  fi
  return "$verdict"
}

mode_label() {
  local safe='^(auto|local|daemon|/[-a-zA-Z0-9_./]*|ssh(-ng)?://([-a-zA-Z0-9_.]+@)?[-a-zA-Z0-9_.]+(:[0-9]+)?)$'
  if [[ $1 == fresh ]]; then
    printf '%s' 'fresh: blank Pi from caches'
  elif [[ $2 =~ $safe ]]; then
    printf 'target: %s' "$2"
  else
    printf '%s' 'target: [store URI redacted]'
  fi
}

report() {
  local rc=$1 headline=$2 mode=$3 markdown=$4 github=$5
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
  if [[ $mode == target ]]; then
    body+='The name-drift check is skipped because paths already present in the target store are omitted.'$'\n'
  fi
  body+='Known limit: signatures are not verified by a dry run.'
  printf '%s\n' "$body"
  if [[ -n $markdown ]]; then
    printf '### %s\n' "$body" >"$markdown" || {
      printf 'INCOMPLETE: Markdown output failed (exit %s)\n' "$?"
      failed=true rc=2
    }
  fi
  if [[ -n $github ]]; then
    printf 'miss=%s\nfailed=%s\n' "$miss" "$failed" >>"$github" || {
      printf 'INCOMPLETE: GitHub output failed (exit %s)\n' "$?"
      rc=2
    }
  fi
  return "$rc"
}

cleanup() {
  # Opt-in for a local operator: keep the private Nix stderr for diagnosis.
  # The path is printed; the content never is (it can carry argv or URLs).
  if [[ -n ${PI_CACHE_KEEP_STDERR:-} && -s $WORK/nix.stderr ]]; then
    if install -m 0600 "$WORK/nix.stderr" "$PI_CACHE_KEEP_STDERR" 2>/dev/null; then
      printf 'pi-cache-miss: raw Nix stderr kept at %s (not printed)\n' "$PI_CACHE_KEEP_STDERR"
    fi
  fi
  # Nix makes source directories in the fresh store read-only.
  find "$WORK" -xdev -type d ! -perm -0200 -exec chmod u+w {} + 2>/dev/null
  find "$WORK" -xdev -delete 2>/dev/null
}

main() {
  local mode=fresh flake=. target_store=ssh-ng://root@rpi5 markdown= github=
  local host= headline rc=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) usage; return 0 ;;
      --mode|--flake|--target-store|--markdown|--github-output)
        if [[ $# -lt 2 || -z $2 ]]; then usage; return 2; fi
        case "$1" in
          --mode) mode=$2 ;;
          --flake) flake=$2 ;;
          --target-store) target_store=$2 ;;
          --markdown) markdown=$2 ;;
          --github-output) github=$2 ;;
        esac
        shift
        ;;
      -*) usage; return 2 ;;
      *) [[ -z $host ]] || { usage; return 2; }; host=$1 ;;
    esac
    shift
  done
  if [[ ! $host =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ || ( $mode != fresh && $mode != target ) ]]; then
    usage
    return 2
  fi
  export LC_ALL=C
  umask 077
  headline="($(mode_label "$mode" "$target_store")) for $host"
  DETAIL=
  if WORK=$(mktemp -d); then
    trap cleanup EXIT
    trap 'exit 2' HUP INT TERM
    check_plan "$mode" "$target_store" "$flake#nixosConfigurations.$host" || rc=$?
  else
    DETAIL="temporary directory setup failed (exit $?)"
    rc=2
  fi
  report "$rc" "$headline" "$mode" "$markdown" "$github"
}

if [[ ${PI_CACHE_LIB:-0} != 1 ]]; then
  main "$@" 2>/dev/null
  exit $?
fi
