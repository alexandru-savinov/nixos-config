#!/usr/bin/env bash
#
# pi-cache-miss.sh — would this flake.lock make the Raspberry Pi build its
# kernel or firmware from source?
#
# Why this exists (NixCon 2026 "corporate trenches" note, #182):
#   `nixos-raspberrypi` deliberately does NOT follow our nixpkgs, so that its
#   kernel/firmware derivations hash-match what the vendor binary cache
#   (nixos-raspberrypi.cachix.org) already holds. That only holds while the
#   vendor cache still HAS those paths. A lock bump to an uncached rev, or an
#   eviction on the vendor side, turns `nixos-rebuild` on the 4 GB Pi into a
#   multi-hour kernel build. Run it on any lock-update PR to catch that
#   before it reaches the device.
#
# What it does (evaluation only, nothing is built or downloaded):
#   1. Reads each host's nix.settings.substituters / trusted-public-keys
#      (hosts/rpi5*/configuration.nix) for Nix options and vendor cache URLs.
#   2. Evaluates system.build.toplevel.drvPath with `nix eval --raw` and reads
#      its derivation closure with `nix-store --query --requisites`.
#   3. Selects kernel / firmware / dtb derivations from the closure and checks
#      the kernel and raspberrypi-firmware name sentinels. A missing sentinel
#      marks the check incomplete.
#   4. Probes candidate outputs directly on the vendor substituters over HTTP
#      (<hash>.narinfo). An output hits on any 200, misses on all 404s, and is
#      otherwise unknown. Reports confirmed misses and marks unknowns incomplete.
#   5. Reports the `nix build --dry-run` will-be-built count for context.
#
# The cache verdict never depends on which outputs are in the local store.
#
# Usage:
#   scripts/pi-cache-miss.sh [--flake REF] [--markdown FILE] [--github-output FILE]
#                            [HOST...]            (default HOST: rpi5 rpi5-full)
# Env:
#   PI_CACHE_NIX_WRAP  optional command prefix for every nix call
#                      (e.g. "flock /tmp/nix-eval.lock").
# Exit:
#   0 = check ran (flagged or not — this is a FLAG, not a gate)
#   2 = usage error / check could not complete

# Heavy Pi derivations, matched on the real names nixos-raspberrypi produces
# (observed 2026-09-28): linux_rpi-bcm2712-<ver>, linux-config-<ver>,
# raspberrypi-firmware-<ver>, raspberrypi-wireless-firmware-<ver>,
# firmware-nonfree, bluez-firmware, linux-firmware-<ver>, *dtbs*, device-tree-overlays.
FLAG_RE='^(linux[_-]rpi[^ ]*|linux-config-[0-9][^ ]*|raspberrypi(-wireless)?-firmware[^ ]*|linux-firmware[^ ]*|firmware-nonfree[^ ]*|bluez-firmware[^ ]*|[^ ]*dtbs[^ ]*|device-tree-overlays[^ ]*)$'
# Cheap local assembly steps (aggregateModules "<kernel>-modules", modules-shrunk,
# initrd, compressed copies, scripts) that are always built on the host and are never
# in any cache — matching the patterns above but not worth a flag.
SKIP_RE='(-modules|-modules-shrunk|-zstd|\.sh|\.conf)$|^initrd-'

# Name-drift sentinels. Every Pi system closure contains a kernel and the boot
# firmware. If the toplevel's derivation closure has no derivation matching
# these, upstream renamed them and FLAG_RE can no longer see a miss: the
# result is "incomplete", never a clean ✓.
KERNEL_SENTINEL_RE='^linux[_-]rpi[^ ]*-[0-9][^ ]*$'
FIRMWARE_SENTINEL_RE='^raspberrypi-firmware-[0-9][^ ]*$'

drv_name() {
  local name=${1##*/}
  name=${name#*-}
  printf '%s\n' "${name%.drv}"
}

select_candidates() {
  local drv name
  while IFS= read -r drv; do
    [[ "$drv" == *.drv ]] || continue
    name=$(drv_name "$drv")
    if [[ "$name" =~ $FLAG_RE && ! "$name" =~ $SKIP_RE ]]; then
      printf '%s\n' "$drv"
    fi
  done <"$1"
}

# Allow the offline test to source the candidate selector.
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
  return
fi
set -euo pipefail

FLAKE="."
MD_OUT=""
GH_OUT=""
HOSTS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --flake) FLAKE="$2"; shift 2 ;;
    --markdown) MD_OUT="$2"; shift 2 ;;
    --github-output) GH_OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^$/ { /^#/p; }' "$0"; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) HOSTS+=("$1"); shift ;;
  esac
done
[ ${#HOSTS[@]} -eq 0 ] && HOSTS=(rpi5 rpi5-full)

# shellcheck disable=SC2206
WRAP=(${PI_CACHE_NIX_WRAP:-})
nixw() { "${WRAP[@]}" nix "$@"; }
nixstorew() { "${WRAP[@]}" nix-store "$@"; }

WORK="$(mktemp -d)"
# If anything aborts the script unexpectedly (set -e), still report the check
# as incomplete (failed=true), so a crash never reads as a clean result.
outputs_written=false
# shellcheck disable=SC2329  # invoked via trap
on_exit() {
  rc=$?
  if ! $outputs_written && [ -n "$GH_OUT" ]; then
    echo "::warning::pi-cache-miss: aborted unexpectedly (exit $rc)" >&2
    { echo "miss=false"; echo "failed=true"; } >>"$GH_OUT"
  fi
  rm -rf "$WORK"
}
trap on_exit EXIT

any_flagged=false
check_failed=false
md_body=""
summary_lines=""

for host in "${HOSTS[@]}"; do
  attr="${FLAKE}#nixosConfigurations.${host}.config.system.build.toplevel"
  settings_json="$WORK/$host.settings.json"
  if ! nixw eval --json "${FLAKE}#nixosConfigurations.${host}.config.nix.settings" \
      --apply 's: { subs = s.substituters or []; keys = s.trusted-public-keys or []; }' \
      >"$settings_json" 2>"$WORK/$host.settings.err"; then
    echo "::warning::pi-cache-miss: could not read nix.settings for $host" >&2
    cat "$WORK/$host.settings.err" >&2
    check_failed=true
    md_body+=$'\n'"#### \`$host\` — ⚠ check could not run (nix.settings eval failed)"$'\n'
    continue
  fi
  # Non-default substituters of the host (i.e. the vendor cache), de-duplicated.
  mapfile -t extra_subs < <(jq -r '.subs[]' "$settings_json" | sed 's:/*$::' \
    | grep -v '^https://cache\.nixos\.org$' | sort -u)
  mapfile -t keys < <(jq -r '.keys[]' "$settings_json" | sort -u)
  vendor_options=(
    --option extra-substituters "${extra_subs[*]:-}"
    --option extra-trusted-public-keys "${keys[*]:-}"
  )

  echo "== $host: checking vendor substituters: ${extra_subs[*]:-none} ==" >&2
  incomplete=""
  : >"$WORK/$host.cand"
  if ! top=$(nixw eval --raw "$attr.drvPath" "${vendor_options[@]}" 2>"$WORK/$host.top.err"); then
    tail -n 20 "$WORK/$host.top.err" >&2
    incomplete="could not evaluate the system toplevel drvPath"
  elif ! nixstorew --query --requisites "$top" >"$WORK/$host.closure" 2>"$WORK/$host.closure.err"; then
    tail -n 20 "$WORK/$host.closure.err" >&2
    incomplete="could not read the derivation closure of $(basename "$top")"
  else
    select_candidates "$WORK/$host.closure" >"$WORK/$host.cand"
    # Check the sentinels against all derivations in the closure.
    closure_names=$(while IFS= read -r drv; do
      if [[ "$drv" == *.drv ]]; then
        drv_name "$drv"
      fi
    done <"$WORK/$host.closure")
    if ! grep -Eq "$KERNEL_SENTINEL_RE" <<<"$closure_names"; then
      incomplete="no kernel derivation matching \`$KERNEL_SENTINEL_RE\` in the system closure (renamed upstream? update FLAG_RE)"
    elif ! grep -Eq "$FIRMWARE_SENTINEL_RE" <<<"$closure_names"; then
      incomplete="no firmware derivation matching \`$FIRMWARE_SENTINEL_RE\` in the system closure (renamed upstream? update FLAG_RE)"
    fi
  fi
  ncand=$(wc -l <"$WORK/$host.cand")

  # Direct probe of the candidates on the vendor substituter(s). This keeps
  # the answer right when the nix-daemon ignored the extra substituter
  # (untrusted user). A candidate is:
  #   substitutable - every output answered 200 on some vendor substituter
  #   flagged       - an output answered 404 on all of them (confirmed miss)
  #   unknown       - any other answer (timeout, 5xx, ...) -> check incomplete,
  #                   never reported as a miss.
  : >"$WORK/$host.flagged"
  probed_hits=0
  probe_unknown=0
  if [ "$ncand" -gt 0 ] && [ ${#extra_subs[@]} -eq 0 ]; then
    # With no vendor substituter configured, none of the candidates can hit.
    cp "$WORK/$host.cand" "$WORK/$host.flagged"
  elif [ "$ncand" -gt 0 ]; then
    # shellcheck disable=SC2046
    if ! nixw derivation show $(cat "$WORK/$host.cand") >"$WORK/$host.show.json" 2>"$WORK/$host.show.err" \
      || ! jq -r 'def abs: if startswith("/nix/store/") then . else "/nix/store/" + . end; (if has("derivations") then .derivations else . end) | to_entries[] | .key as $d | [.value.outputs[] | .path // empty | abs] | "\($d | abs) \(join(" "))"' \
        "$WORK/$host.show.json" >"$WORK/$host.outs"; then
      echo "::warning::pi-cache-miss: could not read candidate outputs for $host" >&2
      tail -n 20 "$WORK/$host.show.err" >&2
      check_failed=true
      md_body+=$'\n'"#### \`$host\` — ⚠ check could not run (derivation show failed)"$'\n'
      continue
    fi
    awk '{for (i=2;i<=NF;i++) print $i}' "$WORK/$host.outs" | sort -u >"$WORK/$host.outpaths"
    # "<code> <sub> <path>" per probe; curl retries transient errors itself.
    : >"$WORK/$host.codes"
    for sub in "${extra_subs[@]}"; do
      # shellcheck disable=SC2016
      xargs -r -P 8 -I{} sh -c '
        h=$(basename "$1" | cut -d- -f1)
        code=$(curl -s -o /dev/null -w "%{http_code}" --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 30 "$2/$h.narinfo") || code=000
        echo "$code $2 $1"' _ {} "$sub" <"$WORK/$host.outpaths" >>"$WORK/$host.codes"
    done
    while read -r drv outs; do
      state=hit
      [ -n "$outs" ] || state=unknown
      for o in $outs; do
        # hit: some sub answered 200 · miss: every sub answered 404 · else unknown
        verdict=$(awk -v p="$o" '
          $3 == p { n++; if ($1 == "200") hit=1; else if ($1 == "404") nf++ }
          END { if (hit) print "hit"; else if (n > 0 && nf == n) print "miss"; else print "unknown" }
        ' "$WORK/$host.codes")
        case "$verdict" in
          hit) ;;
          miss) [ "$state" = unknown ] || state=miss ;;
          *) state=unknown ;;
        esac
      done
      case "$state" in
        hit) probed_hits=$((probed_hits + 1)) ;;
        miss) echo "$drv" >>"$WORK/$host.flagged" ;;
        *) probe_unknown=$((probe_unknown + 1)); echo "  probe inconclusive: $drv" >&2 ;;
      esac
    done <"$WORK/$host.outs"
    # A candidate that derivation show did not return is unknown, not a hit.
    missing_show=$(comm -23 <(sort -u "$WORK/$host.cand") <(awk '{print $1}' "$WORK/$host.outs" | sort -u) | wc -l)
    probe_unknown=$((probe_unknown + missing_show))
  fi
  nflag=$(wc -l <"$WORK/$host.flagged")

  if [ "$probe_unknown" -gt 0 ]; then
    echo "::warning::pi-cache-miss: $probe_unknown candidate(s) for $host got no definitive answer from the vendor cache" >&2
    incomplete="${incomplete:+$incomplete; }vendor cache did not answer definitively for $probe_unknown candidate(s)"
  fi
  if [ -n "$incomplete" ]; then
    echo "::warning::pi-cache-miss: $host check incomplete: $incomplete" >&2
    check_failed=true
  fi

  # The dry-run count is diagnostic. Cache probes and the name-drift check
  # have already finished, whatever the local build plan says.
  count=unknown
  dry_err="$WORK/$host.dry.err"
  if nixw build --dry-run "$attr" "${vendor_options[@]}" >/dev/null 2>"$dry_err"; then
    nix_count=$(awk '
      /derivations? will be built:$/ { inb=1; next }
      /will be fetched/              { inb=0; next }
      inb && /^[[:space:]]+\/nix\/store\/.*\.drv$/ { n++; next }
      inb && !/^[[:space:]]/         { inb=0 }
      END { print n+0 }
    ' "$dry_err")
    declared=$(grep -Eo '(these [0-9]+ derivations|this derivation) will be built' "$dry_err" \
      | sed -E 's/these ([0-9]+).*/\1/; s/this derivation.*/1/' || true)
    declared=${declared:-0}
    if [ "$declared" = "$nix_count" ]; then
      count=$nix_count
    else
      echo "::warning::pi-cache-miss: parsed $nix_count paths but nix declared $declared for $host" >&2
    fi
  else
    echo "::warning::pi-cache-miss: dry-run failed for $host" >&2
    tail -n 30 "$dry_err" >&2
  fi

  note=""
  if [ "$probed_hits" -gt 0 ]; then
    note=" ($probed_hits kernel/firmware derivation(s) found on the vendor cache by direct probe)"
  fi
  if [ -n "$incomplete" ]; then
    note+=" — ⚠ check incomplete: $incomplete"
  fi
  echo "$host: will-be-built=$count flagged=$nflag$note" >&2
  summary_lines+="$host: will-be-built=$count flagged=$nflag"$'\n'

  if [ "$nflag" -gt 0 ]; then
    any_flagged=true
    md_body+=$'\n'"#### \`$host\` — ⚠ $nflag kernel/firmware derivation(s) would be built locally"$'\n\n'
    md_body+="Total will-be-built: **$count**$note"$'\n\n'
    md_body+='```'$'\n'
    while read -r d; do md_body+="$(basename "$d")"$'\n'; done <"$WORK/$host.flagged"
    md_body+='```'$'\n'
  elif [ -n "$incomplete" ]; then
    md_body+=$'\n'"#### \`$host\` — ⚠ check incomplete"$'\n\n'
    md_body+="Total will-be-built: **$count**$note"$'\n'
  else
    md_body+=$'\n'"#### \`$host\` — ✓ Pi kernel/firmware substitutable"$'\n\n'
    md_body+="Total will-be-built: **$count**$note"$'\n'
  fi
  sed 's/^/  /' "$WORK/$host.flagged" >&2
done

if $any_flagged; then
  headline="⚠ **Pi cache miss:** kernel/firmware would be built from source on the device. Do not deploy to the Pi until this is resolved (wait for the vendor cache, or pin \`nixos-raspberrypi\` to a cached rev)."
elif $check_failed; then
  headline="⚠ **Pi cache check did not complete** — see the diagnostics on stderr. Absence of a flag here is NOT a green."
else
  headline="✓ Pi kernel/firmware substitutable from the vendor cache."
fi

md="### Raspberry Pi cache check"$'\n\n'"$headline"$'\n'"$md_body"$'\n'"<sub>scripts/pi-cache-miss.sh — evaluates derivations and probes narinfo on the host's vendor substituters.</sub>"$'\n'

printf '%s\n' "$summary_lines" >&2
if [ -n "$MD_OUT" ]; then printf '%s' "$md" >"$MD_OUT"; else printf '%s' "$md"; fi
if [ -n "$GH_OUT" ]; then
  {
    echo "miss=$any_flagged"
    echo "failed=$check_failed"
  } >>"$GH_OUT"
  outputs_written=true
fi

if $check_failed; then
  exit 2
fi
