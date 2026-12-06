#!/usr/bin/env bash
# Unprivileged advisory check for a blank Pi. Evaluate and dry-run the host
# toplevel in a temporary local store with only the approved binary caches.
# Write the verdict to stdout. Exit 0 for OK, 1 for MISS, 2 for INCOMPLETE.

# Keep these in sync with hosts/rpi5/configuration.nix.
readonly SUBSTITUTERS='https://cache.nixos.org https://nixos-raspberrypi.cachix.org'
readonly TRUSTED_PUBLIC_KEYS='cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY= nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI='

# Label other heavy builds, excluding cheap local assembly steps.
FLAG_RE='^(linux[_-]rpi[^ ]*|linux-config-[0-9][^ ]*|raspberrypi(-wireless)?-firmware[^ ]*|linux-firmware[^ ]*|firmware-nonfree[^ ]*|bluez-firmware[^ ]*|[^ ]*dtbs[^ ]*|device-tree-overlays[^ ]*)$'
SKIP_RE='(-modules|-modules-shrunk|-zstd|\.sh|\.conf)$|^initrd-'
STORE_PATH_RE='/nix/store/[0-9abcdfghijklmnpqrsvwxyz]{32}-[a-zA-Z0-9+._?=-]+'

usage() {
  printf '%s\n' \
    'Usage: pi-cache-miss.sh [--flake REF] HOST' \
    'Run an advisory dry run for a blank Pi (for example, rpi5-full) using the approved caches.' \
    'Exit codes: 0 OK, 1 MISS, 2 INCOMPLETE. Signatures are not verified by a dry run.'
}

harmless_line() {
  local line=$1
  case "$line" in
    *"ignoring the client-specified setting"*|*"ignoring untrusted substituter"*) return 1 ;;
    'evaluation warning:'*|"warning: Git tree '"*"' is dirty"|"warning: Git tree '"*"' has uncommitted changes") return 0 ;;
    "warning: Using 'builtins.derivation' to create a derivation named 'options.json' that references the store path '/nix/store/"*"' without a proper context. The resulting derivation will not have a correct store reference, so this is unreliable and may stop working in the future.") return 0 ;;
    *) return 1 ;;
  esac
}

# Nix lists derivations under "will be built" and outputs under "will be fetched".
# Validate the full plan before using the evidence from either block.
classify() {
  local nix_rc=$1 kernel_drv=$2 kernel_out=$3 firmware_drv=$4 firmware_out=$5
  local line path name block=0 next declared=0 count=0 expected=0
  local kernel=2 firmware=2
  local -a heavy=()
  local plural='([2-9]|[1-9][0-9]+)'
  local size='[0-9]+(\.[0-9]+)? (B|KiB|MiB|GiB|TiB|PiB|EiB)'
  local fetched="will be fetched \\($size download, $size unpacked\\):"
  local built_header="^these $plural derivations will be built:$"
  local fetch_one="^this path $fetched$"
  local fetch_many="^these $plural paths $fetched$"
  local path_line="^[[:blank:]]+($STORE_PATH_RE)$"
  # Evaluation fetches flake sources and copies them into the empty store.
  local eval_copy="^copying path '$STORE_PATH_RE' from 'https://[A-Za-z0-9.-]+(/[A-Za-z0-9._/-]*)?'\\.\\.\\.$"
  local eval_unpack="^unpacking '(github:|https://)[A-Za-z0-9._/?=%+&:-]+' into the Git cache\\.\\.\\.$"

  HEAVY_BUILDS=() MISSES=()
  [[ $nix_rc == 0 ]] || return 2
  while IFS= read -r line || [[ -n $line ]]; do
    if harmless_line "$line"; then
      continue
    elif [[ $block == 0 && ( $line =~ $eval_copy || $line =~ $eval_unpack ) ]]; then
      continue
    elif [[ $line =~ $path_line ]]; then
      path=${BASH_REMATCH[1]}
      case "$block" in
        1)
          [[ $path == *.drv ]] || return 2
          name=${path#*-}
          name=${name%.drv}
          [[ -n $name ]] || return 2
          if [[ $path == "$kernel_drv" ]]; then
            kernel=1
          elif [[ $path == "$firmware_drv" ]]; then
            firmware=1
          elif [[ $name =~ $FLAG_RE && ! $name =~ $SKIP_RE ]]; then
            heavy+=("$name")
          fi
          ;;
        2)
          if [[ $path == "$kernel_out" ]]; then kernel=0; fi
          if [[ $path == "$firmware_out" ]]; then firmware=0; fi
          ;;
        *) return 2 ;;
      esac
      count=$((count + 1))
      continue
    elif [[ $line == 'this derivation will be built:' ]]; then
      next=1 expected=1
    elif [[ $line =~ $built_header ]]; then
      next=1 expected=${BASH_REMATCH[1]}
    elif [[ $line =~ $fetch_one ]]; then
      next=2 expected=1
    elif [[ $line =~ $fetch_many ]]; then
      next=2 expected=${BASH_REMATCH[1]}
    else
      return 2
    fi
    [[ $next -gt $block && $count == "$declared" ]] || return 2
    block=$next declared=$expected count=0
  done
  [[ $count == "$declared" ]] || return 2
  if [[ ${#heavy[@]} -gt 0 ]]; then HEAVY_BUILDS=("${heavy[@]}"); fi
  if [[ $kernel == 1 ]]; then MISSES+=(kernel); fi
  if [[ $firmware == 1 ]]; then MISSES+=(firmware); fi
  if [[ $kernel == 1 || $firmware == 1 ]]; then return 1; fi
  if [[ $kernel == 2 || $firmware == 2 ]]; then return 2; fi
  return 0
}

run_nix() {
  local failure=$1 installable=$2 rc
  shift 2
  # Disable import-from-derivation so evaluation cannot start a build.
  nix "$@" --log-format raw --store "$store" --no-update-lock-file \
    --option substituters "$SUBSTITUTERS" \
    --option trusted-public-keys "$TRUSTED_PUBLIC_KEYS" \
    --option substitute true \
    --option narinfo-cache-positive-ttl 0 \
    --option narinfo-cache-negative-ttl 0 \
    --option allow-import-from-derivation false \
    --option accept-flake-config false \
    -- "$installable" </dev/null 2>>"$stderr" && return 0
  rc=$?
  if grep -Fq "requires lock file changes but they're not allowed due to '--no-update-lock-file'" "$stderr"; then
    DETAIL="lock file update refused (exit $rc)"
  else
    DETAIL="$failure failed (exit $rc)"
  fi
  return 2
}

check_plan() {
  local config=$1 store="$WORK/store" stderr="$WORK/nix.stderr"
  local line verdict=0
  local -a paths=()
  mkdir "$store" || { DETAIL="fresh store setup failed (exit $?)"; return 2; }
  # The local store rejects symlink components, including macOS's /var.
  store=$(cd -P -- "$store" && pwd -P) || { DETAIL="fresh store setup failed (exit $?)"; return 2; }

  run_nix 'sentinel evaluation' "$config" eval --raw --apply '
    config:
    let
      kernel = config.boot.kernelPackages.kernel;
      firmware = config.boot.loader.raspberry-pi.firmwarePackage;
    in builtins.concatStringsSep "\n" [
      kernel.drvPath kernel.outPath firmware.drvPath firmware.outPath
    ]
  ' >"$WORK/sentinels" || return 2
  while IFS= read -r line || [[ -n $line ]]; do
    paths+=("$line")
  done <"$WORK/sentinels"
  if [[ ${#paths[@]} != 4 ||
    ! ${paths[0]} =~ ^${STORE_PATH_RE}\.drv$ || ! ${paths[1]} =~ ^${STORE_PATH_RE}$ ||
    ! ${paths[2]} =~ ^${STORE_PATH_RE}\.drv$ || ! ${paths[3]} =~ ^${STORE_PATH_RE}$ ]]; then
    DETAIL='invalid sentinel paths (exit 2)'
    return 2
  fi

  run_nix 'dry-run' "$config.system.build.toplevel" build --dry-run >/dev/null || return 2
  classify 0 "${paths[@]}" <"$stderr" || verdict=$?
  if [[ $verdict == 2 ]]; then DETAIL='dry-run classification failed (exit 2)'; fi
  return "$verdict"
}

report() {
  local rc=$1 host=$2 verdict
  case "$rc" in
    0) verdict=OK ;;
    1) verdict=MISS ;;
    *) verdict=INCOMPLETE ;;
  esac
  printf '%s (fresh: blank Pi from caches) for %s\n\n' "$verdict" "$host"
  if [[ -n $DETAIL ]]; then printf 'pi-cache-miss: %s\n\n' "$DETAIL"; fi
  if [[ $rc == 1 ]]; then printf 'Missing from caches: %s\n\n' "${MISSES[*]}"; fi
  if [[ $rc != 2 && ${#HEAVY_BUILDS[@]} -gt 0 ]]; then
    printf 'Other heavy builds:\n'
    printf -- '- %s\n' "${HEAVY_BUILDS[@]}"
    printf '\n'
  fi
  printf '%s\n' 'Known limit: signatures are not verified by a dry run.'
  return "$rc"
}

cleanup() {
  # Nix makes source directories in the fresh store read-only.
  find "$WORK" -xdev -type d ! -perm -0200 -exec chmod u+w {} +
  find "$WORK" -xdev -delete
}

main() (
  local flake=. host= rc=0 WORK DETAIL=
  export LC_ALL=C
  umask 077
  if [[ $# == 1 && ( $1 == -h || $1 == --help ) ]]; then usage; return 0; fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --flake)
        if [[ $# -lt 2 || -z $2 ]]; then usage; return 2; fi
        if [[ $2 == -* ]]; then printf '%s\n' 'INCOMPLETE: unsupported arguments'; return 2; fi
        flake=$2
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
  if WORK=$(mktemp -d "${TMPDIR:-/tmp}/pi-cache-miss.XXXXXXXX"); then
    trap cleanup EXIT
    trap 'exit 2' HUP INT TERM
    export XDG_CACHE_HOME="$WORK/cache"
    check_plan "$flake#nixosConfigurations.$host.config" || rc=$?
  else
    DETAIL="temporary directory setup failed (exit $?)"
    rc=2
  fi
  report "$rc" "$host"
) 2>/dev/null

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
