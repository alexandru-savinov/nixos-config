#!/usr/bin/env bash
# Failure-injection test for scripts/rpi5-gate.sh (Mythos's contract, item 7).
#
#   bash tests/rpi5-gate-test.sh <scripts/rpi5-gate.sh> <tests/fixtures/rpi5-gate>
#
# Each case runs a copy of the shipped script that differs only in its CONSTANTS
# block, against stubbed git, nix, nix-store, nix-env and sudo, a fake store and
# a fake /boot/firmware. The fixtures are the real Pi output of 2026-12-11.
# Every failure case must exit non-zero, never print the success line and never
# reach sudo (the activation). Positive controls must switch exactly once.
set -euo pipefail

SHIPPED=$1
FIX=$2
W=$(mktemp -d)
W=$(cd "$W" && pwd -P) # no symlink in the fake store's path, as in /nix/store
if [ -z "${RPI5_GATE_TEST_KEEP:-}" ]; then trap 'chmod -R u+w "$W" 2> /dev/null || :; find "$W" -xdev -delete' EXIT; else echo "keeping $W"; fi
fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1: $2"; fails=$((fails + 1)); }

# Real tools the script may use, and nothing else: an undeclared dependency then
# breaks the positive control instead of passing unnoticed.
REAL=$W/realbin
mkdir -p "$REAL"
for t in bash env flock sha256sum sort grep sed awk cmp cp diff readlink mkdir mktemp jq split wc cat tail find ln rm touch chmod printf sleep; do
  ln -s "$(command -v "$t")" "$REAL/$t"
done

# Fake store paths: 32 characters from the store alphabet.
h() { printf '%032d' "$1"; }

# setup <case>: a fresh case directory with stubs, fake systems and firmware.
setup() {
  C=$W/$1
  mkdir -p "$C"/{bin,store,home,checkout,profiles,fw/nixos/default}
  S=$C/store
  REV=23e954d4a0e33513636cfa723b4c023354142ff5
  # The fixtures with /nix/store pointed at the fake store.
  for f in plan build confirm; do sed "s|/nix/store|$S|g" "$FIX/$f.txt" > "$C/$f.txt"; done
  # The re-plan: the plan without its fetch section.
  awk '/will be fetched/ {f = 1; next} f && /^  / {next} {f = 0; print}' "$C/plan.txt" > "$C/replan.txt"
  TOP=$(tail -n 1 "$C/build.txt")
  CUR=$S/$(h 1)-nixos-system-rpi5-current
  DRV=$S/9162h78wfh5kdwhflc3ampcabzr3xq4d-nixos-system-rpi5-25.11.20260313.3e20095.drv
  CFG=$S/$(h 2)-config.txt
  printf '# generated\nkernel=kernel.img\nos_prefix=nixos/default/\ninitramfs initrd followkernel\n' > "$CFG"
  FWI=$S/$(h 3)-install-firmware.sh
  printf '#!/bin/sh\ncp %s "$target/config.txt"\n' "$CFG" > "$FWI"
  LOADER_SH=$S/$(h 4)-nixos-generations-builder.sh
  printf '#!/bin/sh\n%s -c "$default" -d "$fwtarget"\n' "$FWI" > "$LOADER_SH"
  LOADER="$LOADER_SH -g 4 -f /boot/firmware -c"
  for x in linux initrd dtbs; do mkdir -p "$S/$(h 5)-$x"; done
  mksys "$CUR"
  mksys "$TOP"
  # The gated system's switch-to-configuration is the activation stub.
  cat > "$TOP/bin/switch-to-configuration" << EOF
#!$REAL/bash
export INSTALL_BOOTLOADER='$LOADER'
echo switch >> "$C/activate.log"
. "$C/scenario"
[ -n "\${act_no_current:-}" ] || ln -sfn "$TOP" "$C/current"
cp "\${act_cfg:-$CFG}" "$C/fw/config.txt"
[ -z "\${act_edit_config:-}" ] || echo "dtoverlay=extra" >> "$C/fw/config.txt"
if [ -n "\${act_wrong_next:-}" ]; then echo "$CUR" > "$C/fw/nixos/default/system-link"; else echo "$TOP" > "$C/fw/nixos/default/system-link"; fi
exit "\${act_rc:-0}"
EOF
  chmod +x "$TOP/bin/switch-to-configuration"
  ln -s "$CUR" "$C/current"
  ln -s "$CUR" "$C/booted"
  ln -s "$CUR" "$C/profiles/system-382-link"
  ln -s system-382-link "$C/profiles/system"
  cp "$CFG" "$C/fw/config.txt"
  echo "$CUR" > "$C/fw/nixos/default/system-link"
  # The closure: the plan's paths, the systems' parts, and the derivation itself.
  { echo "$DRV"; grep -oE "$S/[^ ']+" "$C/plan.txt" | sort -u; echo "$CUR"; echo "$S/$(h 5)-linux"; } > "$C/closure.txt"
  : > "$C/scenario"
  stubs
  # The tested copy: the shipped script with only its CONSTANTS block replaced.
  {
    sed '/^# BEGIN CONSTANTS/,$d' "$SHIPPED"
    cat << EOF
# BEGIN CONSTANTS (the test replaces exactly these lines; nothing else differs)
GATE_ENV=$REAL/env
GATE_BASH=$REAL/bash
GATE_PATH=$C/bin:$REAL
GATE_HOME=$C/home
CHECKOUT=$C/checkout
LOCK=$C/home/.rpi5-gate.lock
STORE=$S
CURRENT=$C/current
BOOTED=$C/booted
PROFILE=$C/profiles/system
FIRMWARE=$C/fw
EOF
    sed '1,/^# END CONSTANTS/{/^# END CONSTANTS/!d}' "$SHIPPED"
  } > "$C/rpi5-gate.sh"
  chmod +x "$C/rpi5-gate.sh"
}

# mksys <path>: a system with kernel, initrd, dtbs, kernel-params, bootspec, loader.
mksys() {
  mkdir -p "$1/bin"
  ln -s "$S/$(h 5)-linux" "$1/kernel"
  ln -s "$S/$(h 5)-initrd" "$1/initrd"
  ln -s "$S/$(h 5)-dtbs" "$1/dtbs"
  echo "console=tty1 init=$1/init" | sed "s|$1|SYS|" > "$1/kernel-params"
  printf '{"org.nixos.bootspec.v1":{"init":"%s/init","kernel":"%s","label":"NixOS %s"}}\n' "$1" "$S/$(h 5)-linux" "$(basename "$1")" > "$1/boot.json"
  # The line makeWrapper --set writes into the real switch-to-configuration wrapper.
  printf "#!/bin/sh\nexport INSTALL_BOOTLOADER='%s'\n" "$LOADER" > "$1/bin/switch-to-configuration"
}

stubs() {
  local B=$C/bin
  cat > "$B/git" << EOF
#!$REAL/bash
. "$C/scenario"
n=\$(cat "$C/git.n" 2> /dev/null || echo 0); n=\$((n + 1)); echo \$n > "$C/git.n"
case "\$*" in
  "status --porcelain") [ -z "\${git_fail:-}" ] || exit 128; [ "\$n" -lt "\${dirty_from:-999}" ] || echo " M flake.nix" ;;
  "rev-parse HEAD") if [ "\$n" -ge "\${rev_moves_from:-999}" ]; then echo 1111111111111111111111111111111111111111; else echo "\${rev:-$REV}"; fi ;;
  *) echo "unexpected git \$*" >&2; exit 2 ;;
esac
EOF
  cat > "$B/nix" << EOF
#!$REAL/bash
. "$C/scenario"
env > "$C/nix.env"
# The exact argument vector of each call the script makes; anything else exits 2.
F="git+file://$C/checkout?ref=HEAD&rev=\${rev:-$REV}#nixosConfigurations.rpi5-full.config.system.build"
TTL="[--no-update-lock-file][--option][narinfo-cache-positive-ttl][0][--option][narinfo-cache-negative-ttl][0][--option][allow-import-from-derivation][false]"
EV="[eval][--raw][--no-update-lock-file][--option][allow-import-from-derivation][false]"
a=\$(printf '[%s]' "\$@")
case "\$a" in
  "[config][show][fallback]" | "[build][--dry-run]\$TTL[\$F.toplevel]" | "\$EV[\$F.toplevel.drvPath]" | "\$EV[\$F.installBootLoader]") ;;
  "[build][--out-link][\$3][--print-out-paths]\$TTL[--option][builders][][\$F.toplevel]") ;;
  *) echo "unexpected nix argv: \$a" >&2; exit 2 ;;
esac
case "\$1 \$2" in
  "config show") echo "\${fallback:-false}" ;;
  "build --dry-run")
    n=\$(cat "$C/dry.n" 2> /dev/null || echo 0); n=\$((n + 1)); echo \$n > "$C/dry.n"
    eval "f=\\\${dry\${n}:-}"; eval "rc=\\\${dry\${n}_rc:-0}"
    [ -n "\$f" ] || case \$n in 1) f=plan ;; 2) f=replan ;; *) f=confirm ;; esac
    cat "$C/\$f.txt" >&2; exit "\$rc" ;;
  "eval --raw")
    eval_n=\$(cat "$C/eval.n" 2> /dev/null || echo 0); eval_n=\$((eval_n + 1)); echo \$eval_n > "$C/eval.n"
    [ -z "\${eval_rc:-}" ] || exit "\$eval_rc"
    [ -z "\${eval_warn:-}" ] || echo "warning: \$eval_warn" >&2
    case "\${@: -1}" in
      *.toplevel.drvPath) printf '%s' "\${drv:-$DRV}" ;;
      *.installBootLoader) printf '%s' "\${loader-$LOADER}" ;;
      *) exit 1 ;;
    esac ;;
  "build --out-link")
    ln -sfn "\${top_link:-$TOP}" "\$3"
    [ -z "\${build_extra:-}" ] || echo "\$build_extra" >&2
    cat "$C/build.txt" >&2
    exit "\${build_rc:-0}" ;;
  *) echo "unexpected nix \$*" >&2; exit 2 ;;
esac
EOF
  cat > "$B/nix-store" << EOF
#!$REAL/bash
. "$C/scenario"
case "\$1" in
  --realise)
    n=\$(cat "$C/realise.n" 2> /dev/null || echo 0); n=\$((n + 1)); echo \$n > "$C/realise.n"
    [ "\$n" != "\${realise_fail_on:-0}" ] || { echo "error: cannot fetch" >&2; exit 1; }
    root=\$3; shift 4; i=0
    for p in "\$@"; do
      case \$p in *.drv) echo "would build \$p" >> "$C/built-by-realise"; esac
      [ -e "\$p" ] || mkdir -p "\$p"
      if [ \$i -eq 0 ]; then ln -sfn "\$p" "\$root"; else ln -sfn "\$p" "\$root-\$i"; fi
      i=\$((i + 1)); echo "\$p"
    done ;;
  --query) cat "$C/closure.txt"; [ -z "\${closure_extra:-}" ] || echo "\$closure_extra" ;;
  *) echo "unexpected nix-store \$*" >&2; exit 2 ;;
esac
EOF
  cat > "$B/nix-env" << EOF
#!$REAL/bash
echo nix-env >> "$C/activate.log"
[ "\$1 \$3" = "-p --set" ] || exit 2
ln -sfn "\$4" "$C/profiles/system-383-link"; ln -sfn system-383-link "$C/profiles/system"
EOF
  cat > "$B/sudo" << EOF
#!$REAL/bash
{ printf '[%s]' "\$@"; echo; } >> "$C/sudo.log"
exec "\$@"
EOF
  # systemd-run: apply each -E NAME=VALUE, skip the other options, run the command.
  cat > "$B/systemd-run" << EOF
#!$REAL/bash
while [ \$# -gt 0 ]; do
  case \$1 in
    -E) export "\$2"; shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
exec "\$@"
EOF
  chmod +x "$B"/*
}

# run <args...>: run the tested copy; output in $C/out, status in $RC.
# The shebang is "#!/run/current-system/sw/bin/bash -p"; the test runs the same
# interpreter mode with its own bash (the shebang itself is checked below).
run() { RC=0; "$REAL/bash" -p "$C/rpi5-gate.sh" "$@" > "$C/out" 2>&1 || RC=$?; }
token() { "$REAL/bash" -p "$C/rpi5-gate.sh" plan rpi5-full 2>&1 | sed -n 's/^  scripts\/rpi5-gate.sh switch rpi5-full //p'; : > "$C/dry.n"; rm -f "$C/dry.n" "$C/git.n" "$C/eval.n"; }

# expect_stop <name>: non-zero, no success line, nothing activated.
expect_stop() {
  if [ "$RC" -eq 0 ]; then fail "$1" "exit 0"; return; fi
  if grep -q '^switched to' "$C/out"; then fail "$1" "printed the success line"; return; fi
  if [ -e "$C/sudo.log" ] || [ -e "$C/activate.log" ]; then fail "$1" "reached activation"; return; fi
  if [ -e "$C/built-by-realise" ]; then fail "$1" "handed a .drv to nix-store --realise"; return; fi
  if [ -n "${2:-}" ] && ! grep -qF -- "$2" "$C/out"; then fail "$1" "no '$2' in: $(tail -n 1 "$C/out")"; return; fi
  pass "$1"
}
# expect_post_stop <name>: activated once, then a post-activation check stopped it.
expect_post_stop() {
  if [ "$RC" -eq 0 ] || grep -q '^switched to' "$C/out"; then fail "$1" "succeeded"; return; fi
  if [ "$(cat "$C/activate.log" 2> /dev/null)" != "$(printf 'nix-env\nswitch')" ]; then fail "$1" "activation log: $(cat "$C/activate.log" 2> /dev/null)"; return; fi
  if [ -n "${2:-}" ] && ! grep -qF -- "$2" "$C/out"; then fail "$1" "no '$2' in: $(tail -n 1 "$C/out")"; return; fi
  pass "$1"
}
expect_switch() {
  if [ "$RC" -ne 0 ]; then fail "$1" "exit $RC: $(tail -n 2 "$C/out" | tr '\n' ' ')"; return; fi
  if [ "$(tail -n 1 "$C/out")" != "switched to $TOP at $REV" ]; then fail "$1" "last line: $(tail -n 1 "$C/out")"; return; fi
  if [ "$(cat "$C/activate.log")" != "$(printf 'nix-env\nswitch')" ]; then fail "$1" "activation log: $(cat "$C/activate.log")"; return; fi
  local want_sudo
  want_sudo=$(printf '[nix-env][-p][%s][--set][%s]\n' "$C/profiles/system" "$TOP"
    printf '[systemd-run][-E][NIXOS_INSTALL_BOOTLOADER=0][--collect][--no-ask-password][--pipe][--quiet][--wait][--service-type=exec][--unit=rpi5-gate-switch-to-configuration][%s][switch]' "$TOP/bin/switch-to-configuration")
  if [ "$(cat "$C/sudo.log")" != "$want_sudo" ]; then fail "$1" "sudo argv: $(cat "$C/sudo.log")"; return; fi
  local r s
  r=$(grep -n -- '--switch-generation 382 && sudo' "$C/out" | cut -d: -f1 | head -n 1)
  s=$(grep -n '^switched to' "$C/out" | cut -d: -f1)
  if [ -z "$r" ] || [ "$r" -ge "$s" ]; then fail "$1" "no recovery line with generation 382 before activation"; return; fi
  pass "$1"
}
# case <name> <scenario lines...>: setup, write the scenario, get a token.
scen() { setup "$1"; shift; local kv; for kv in "$@"; do printf '%s=%q\n' "${kv%%=*}" "${kv#*=}"; done > "$C/scenario"; }
# sv <key> <value>: add to this case's scenario after setup (so $S, $CUR, $TOP are this case's).
sv() { printf '%s=%q\n' "$1" "$2" >> "$C/scenario"; }
# accept_run <token>: run once to read the boot change hash, then switch accepting it.
accept_run() {
  run switch rpi5-full "$1"; local h; h=$(sed -n 's/^boot change hash: //p' "$C/out")
  rm -f "$C/dry.n" "$C/git.n" "$C/eval.n" "$C/realise.n"
  run switch rpi5-full "$1" --accept-boot-change "$h"
}
# newloader: the gated system runs a new loader installer whose config.txt differs.
newloader() {
  CFG2=$S/$(h 11)-config.txt
  printf '# generated\nkernel=kernel.img\nos_prefix=nixos/default/\ninitramfs initrd followkernel\ndtoverlay=gated\n' > "$CFG2"
  printf '#!/bin/sh\ncp %s "$target/config.txt"\n' "$CFG2" > "$S/$(h 10)-install-firmware.sh"
  printf '#!/bin/sh\n%s -c "$default" -d "$fwtarget"\n' "$S/$(h 10)-install-firmware.sh" > "$S/$(h 9)-nixos-generations-builder.sh"
  NEWL="$S/$(h 9)-nixos-generations-builder.sh -g 4 -f /boot/firmware -c"
  sed -i "s|^export INSTALL_BOOTLOADER=.*|export INSTALL_BOOTLOADER='$NEWL'|" "$TOP/bin/switch-to-configuration"
  sv loader "$NEWL"
}

# The tested copy differs from the shipped script only inside CONSTANTS.
setup bytes
if cmp -s <(sed '/^# BEGIN CONSTANTS/,/^# END CONSTANTS/d' "$SHIPPED") <(sed '/^# BEGIN CONSTANTS/,/^# END CONSTANTS/d' "$C/rpi5-gate.sh") \
  && [ "$(grep -c '^# BEGIN CONSTANTS' "$C/rpi5-gate.sh")" = 1 ]; then pass "tested copy = shipped bytes outside CONSTANTS"
else fail bytes "the tested copy differs outside CONSTANTS"; fi

[ "$(head -n 1 "$SHIPPED")" = "#!/run/current-system/sw/bin/bash -p" ] && pass "shebang is bash -p" || fail shebang "$(head -n 1 "$SHIPPED")"
[ -x "$SHIPPED" ] && pass "the shipped script is executable" || fail exec "not executable"

# --- positive controls ---
scen success
T=$(token)
[ -n "$T" ] && pass "plan prints a token" || fail "plan" "no token"
run switch rpi5-full "$T"; expect_switch "switch: success, one activation, recovery line first"
grep -q 'would build' "$C/out" && fail "success" "realise asked to build" || :

# The scrub: poison NIX_CONFIG, BASH_ENV, PATH and an exported function.
scen scrub
T=$(token)
echo "touch $C/bash-env-ran" > "$C/bashenv"
mkdir -p "$C/evil"; printf '#!/bin/sh\ntouch %s/evil-ran\n' "$C" > "$C/evil/git"; chmod +x "$C/evil/git"
RC=0
( export NIX_CONFIG="substituters = http://evil" BASH_ENV="$C/bashenv" PATH="$C/evil:$PATH"
  git() { touch "$C/fn-ran"; }; export -f git
  "$REAL/bash" -p "$C/rpi5-gate.sh" switch rpi5-full "$T" ) > "$C/out" 2>&1 || RC=$?
expect_switch "scrub: poisoned caller still switches cleanly"
for m in bash-env-ran evil-ran fn-ran; do [ ! -e "$C/$m" ] && pass "scrub: no $m" || fail scrub "$m"; done
grep -q NIX_CONFIG "$C/nix.env" && fail scrub "NIX_CONFIG reached nix" || pass "scrub: NIX_CONFIG did not reach nix"

# Accepting a boot change: the hash is the same across runs, a wrong one is refused.
scen boot-accept
rm "$TOP/kernel"; ln -s "$S/$(h 6)-linux" "$TOP/kernel"; mkdir -p "$S/$(h 6)-linux"
T=$(token)
run switch rpi5-full "$T"; expect_stop "boot change without accept" "only the owner may continue"
H1=$(sed -n 's/^boot change hash: //p' "$C/out")
rm -f "$C/dry.n" "$C/git.n" "$C/eval.n" "$C/realise.n"
run switch rpi5-full "$T" --accept-boot-change "$(printf '%064d' 0)"; expect_stop "boot change with a wrong hash"
H2=$(sed -n 's/^boot change hash: //p' "$C/out")
[ -n "$H1" ] && [ "$H1" = "$H2" ] && pass "boot change hash is stable across runs" || fail boot-hash "$H1 vs $H2"
rm -f "$C/dry.n" "$C/git.n" "$C/eval.n" "$C/realise.n"
run switch rpi5-full "$T" --accept-boot-change "$H1"; expect_switch "boot change accepted with the right hash"

# --- one case per guard: each must stop before activation ---
stage2() { RC=0; "$REAL/env" -i "$@" "$REAL/bash" --noprofile --norc "$C/rpi5-gate.sh" --stage2 plan rpi5-full > "$C/out" 2>&1 || RC=$?; }
scen stage1-p; RC=0; "$REAL/bash" "$C/rpi5-gate.sh" plan rpi5-full > "$C/out" 2>&1 || RC=$?; expect_stop "stage1-p: not through another shell" "run scripts/rpi5-gate.sh directly"
scen env-names; stage2 HOME="$C/home" PATH="$C/bin:$REAL" NIX_CONFIG=x; expect_stop "env-names" "unexpected environment variable NIX_CONFIG"
scen env-func; stage2 HOME="$C/home" PATH="$C/bin:$REAL" 'BASH_FUNC_git%%=() { :; }'; expect_stop "env-names: exported function" "unexpected environment variable BASH_FUNC_git"
scen env-values; stage2 HOME=/ PATH="$C/bin:$REAL"; expect_stop "env-values" "HOME or PATH"
scen tools; T=$(token); rm "$REAL/jq"; run switch rpi5-full "$T"; ln -s "$(command -v jq)" "$REAL/jq"; expect_stop "tools" "jq not found"
scen lock; T=$(token); flock "$C/home/.rpi5-gate.lock" sleep 30 & LP=$!; sleep 1; run switch rpi5-full "$T"; kill $LP; wait $LP 2> /dev/null || :; expect_stop "lock" "holds"
scen clean-start dirty_from=1; run switch rpi5-full x; expect_stop "clean-start" "not clean"
scen git-fails git_fail=1; run switch rpi5-full x; expect_stop "git-status: a failing git status stops the run" "git status failed"
scen rev rev=notarev; run switch rpi5-full x; expect_stop "rev" "bad revision"
scen fallback fallback=true; run switch rpi5-full x; expect_stop "fallback" "fallback is true"
scen dry-exit dry1_rc=1; run switch rpi5-full x; expect_stop "dry-exit" "exited 1"
scen no-error; T=$(token); echo "error: boom" >> "$C/plan.txt"; run switch rpi5-full "$T"; expect_stop "no-error" "error in the plan"
scen known-warnings; T=$(token); echo "warning: something new" >> "$C/plan.txt"; run switch rpi5-full "$T"; expect_stop "known-warnings" "unknown warning in the plan"
scen buildable; T=$(token); printf "don't know how to build these paths:\n  %s/%s-x\n" "$S" "$(h 7)" >> "$C/plan.txt"; run switch rpi5-full "$T"; expect_stop "buildable" "unbuildable"
scen token; run switch rpi5-full "$(printf '%064d' 0)"; expect_stop "token" "the plan changed"
scen fetch-count; sed -i 's/^these 28 paths will be fetched/these 29 paths will be fetched/' "$C/plan.txt"; T=$(token); run switch rpi5-full "$T"; expect_stop "fetch-count" "the plan says 29"
scen fetch-paths; sed -i "s|^these 28 paths will be fetched\\(.*\\)|these 29 paths will be fetched\\1\\n  $S/$(h 8)-evil.drv|" "$C/plan.txt"; T=$(token); run switch rpi5-full "$T"; expect_stop "fetch-paths" "not a plain store path"
scen fetch-singular; awk -v s="$S/$(h 9)-one" '/will be fetched/ {print "this path will be fetched (0.01 MiB download, 0.02 MiB unpacked):"; print "  " s; f = 1; next} f && /^  / {next} {f = 0; print}' "$C/plan.txt" > "$C/p1"; mv "$C/p1" "$C/plan.txt"; T=$(token); run switch rpi5-full "$T"; expect_switch "fetch-singular: a one-path plan switches"
scen fetch-exit realise_fail_on=1; T=$(token); run switch rpi5-full "$T"; expect_stop "fetch-exit" "the fetch failed"
scen drv; sv drv "$S/not-a-drv"; T=$(token); run switch rpi5-full "$T"; expect_stop "drv" "bad derivation path"
scen eval-exit eval_rc=3; T=$(token); run switch rpi5-full "$T"; expect_stop "eval-exit" "exited 3"
scen eval-warning "eval_warn=surprise"; T=$(token); run switch rpi5-full "$T"; expect_stop "eval stderr is checked" "unknown warning in the eval-drv"
scen closure-paths; sv closure_extra "$S/$(h 9)-bad path"; T=$(token); run switch rpi5-full "$T"; expect_stop "closure-paths" "not a plain store path in the closure"
scen root-exit realise_fail_on=2; T=$(token); run switch rpi5-full "$T"; expect_stop "root-exit" "rooting the closure failed"
scen replan-fetch dry2=plan; T=$(token); run switch rpi5-full "$T"; expect_stop "replan-fetch" "still fetches"
scen replan-list; T=$(token); sed -i '0,/\.drv$/{/\.drv$/d}; s/^these 37 derivations will be built/these 36 derivations will be built/' "$C/replan.txt"; run switch rpi5-full "$T"; expect_stop "replan-list" "the build list changed"
scen build-exit build_rc=1; T=$(token); run switch rpi5-full "$T"; expect_stop "build-exit" "the build exited 1"
scen build-list; sv build_extra "building '$S/$(h 9)-evil.drv'..."; T=$(token); run switch rpi5-full "$T"; expect_stop "build-list" "not in the plan"
scen build-list-elsewhere; sv build_extra "building '/elsewhere/$(h 9)-evil.drv'..."; T=$(token); run switch rpi5-full "$T"; expect_stop "build-list: a derivation outside the store prefix" "not in the plan"
scen top; sv top_link "$CUR"; T=$(token); run switch rpi5-full "$T"; expect_stop "top" "out-link is not the built toplevel"
scen confirm-empty dry3=replan; T=$(token); run switch rpi5-full "$T"; expect_stop "confirm-empty" "not empty"
scen one-match; T=$(token); printf '# %s/%s-nixos-generations-builder.sh\n' "$S" "$(h 9)" >> "$CUR/bin/switch-to-configuration"; run switch rpi5-full "$T"; expect_stop "one-match" "expected one boot loader installer"
scen os-prefix-count; T=$(token); for f in "$CFG" "$C/fw/config.txt"; do echo "os_prefix=nixos/default/" >> "$f"; done; run switch rpi5-full "$T"; expect_stop "os-prefix-count" "2 os_prefix lines"
scen loader-gated; T=$(token); printf '#!/bin/sh\n' > "$C/stc"; cat "$C/stc" > "$TOP/bin/switch-to-configuration"; run switch rpi5-full "$T"; expect_stop "loader-gated" "does not run its own loader"
scen boot-kernel-params; T=$(token); echo "quiet" >> "$TOP/kernel-params"; run switch rpi5-full "$T"; expect_stop "boot: kernel-params differ" "only the owner"
scen boot-json; T=$(token); sed -i 's/"kernel"/"kernelx"/' "$TOP/boot.json"; run switch rpi5-full "$T"; expect_stop "boot: boot.json differs" "only the owner"
scen boot-config; T=$(token); echo "dtoverlay=by-hand" >> "$C/fw/config.txt"; run switch rpi5-full "$T"; expect_stop "boot: live config.txt differs from the generated one" "only the owner"
scen boot-next; T=$(token); echo "$S/$(h 9)-other" > "$C/fw/nixos/default/system-link"; run switch rpi5-full "$T"; expect_stop "boot: next boot is not the running system" "only the owner"
scen boot-booted; T=$(token); ln -sfn "$TOP" "$C/booted"; run switch rpi5-full "$T"; expect_stop "boot: running is not booted" "only the owner"
scen boot-loader; T=$(token); cp "$LOADER_SH" "$S/$(h 9)-nixos-generations-builder.sh"; printf "#!/bin/sh\nexport INSTALL_BOOTLOADER='%s/%s-nixos-generations-builder.sh -g 4 -f /boot/firmware -c'\n" "$S" "$(h 9)" > "$CUR/bin/switch-to-configuration"; run switch rpi5-full "$T"; expect_stop "boot: a new loader installer" "loader installer: $LOADER is new"
scen unreadable; T=$(token); chmod 000 "$CUR/kernel-params"; run switch rpi5-full "$T"; chmod 644 "$CUR/kernel-params"; expect_stop "an unreadable file stops" "cannot compare kernel-params"
scen generation; T=$(token); ln -sfn not-a-generation "$C/profiles/system"; run switch rpi5-full "$T"; expect_stop "generation" "cannot read the system generation"
scen profile-current; T=$(token); mkdir -p "$S/$(h 9)-other-system"; ln -sfn "$S/$(h 9)-other-system" "$C/profiles/system-383-link"; ln -sfn system-383-link "$C/profiles/system"; run switch rpi5-full "$T"; expect_stop "profile-current: the profile is not the running system" "not the running system"
scen clean-end; T=$(token); echo "dirty_from=3" > "$C/scenario"; run switch rpi5-full "$T"; expect_stop "clean-end" "no longer clean"
scen head-end; T=$(token); echo "rev_moves_from=4" > "$C/scenario"; run switch rpi5-full "$T"; expect_stop "head-end" "HEAD moved"

# --- the build list matches its header (GUARD build-count) ---
# A reformatted .drv line, in both dry runs, for a derivation the fixture build does not build.
F6='flatland-ill_006\.png\.drv'
scen build-count-suffix; sed -i "s|^\(  .*-$F6\)\$|\1 (out)|" "$C/plan.txt" "$C/replan.txt"; T=$(token); run switch rpi5-full "$T"; expect_stop "build-count: a .drv line with a suffix" "its header says 37"
scen build-count-tab; sed -i "s|^  \(.*-$F6\)\$|\t\1|" "$C/plan.txt" "$C/replan.txt"; T=$(token); run switch rpi5-full "$T"; expect_stop "build-count: a tab-indented .drv line" "its header says 37"
# A reworded header with the .drv lines intact must not read as an empty build list.
scen build-count-header; sed -i 's/^these 37 derivations will be built:/these 37 derivations are going to be built:/' "$C/plan.txt" "$C/replan.txt"; T=$(token); run switch rpi5-full "$T"; expect_stop "build-count: a reworded header" "its header says 0"
scen build-singular
for f in plan replan; do awk -v d="  $DRV" '/will be built/ {print "this derivation will be built:"; print d; f = 1; next} f && /^  / {next} {f = 0; print}' "$C/$f.txt" > "$C/p1"; mv "$C/p1" "$C/$f.txt"; done
awk -v d="'$DRV'" '/^building / && index($0, d) == 0 {next} {print}' "$C/build.txt" > "$C/p1"; mv "$C/p1" "$C/build.txt"
T=$(token); run switch rpi5-full "$T"; expect_switch "build-count: a one-derivation plan switches"

# --- the loader line matches exactly, not as a substring ---
scen loader-trailing; T=$(token); printf "#!/bin/sh\nexport INSTALL_BOOTLOADER='%s -v'\n" "$LOADER" > "$CUR/bin/switch-to-configuration"; run switch rpi5-full "$T"; expect_stop "boot: the running loader has one more trailing flag" "only the owner"
scen loader-g; NEWL="$LOADER_SH -f /boot/firmware -c -g 1"; sv loader "$NEWL"
sed -i "s|^export INSTALL_BOOTLOADER=.*|export INSTALL_BOOTLOADER='$NEWL'|" "$TOP/bin/switch-to-configuration"
printf "#!/bin/sh\nexport INSTALL_BOOTLOADER='%s0'\n" "$NEWL" > "$CUR/bin/switch-to-configuration"
T=$(token); run switch rpi5-full "$T"; expect_stop "boot: loader -g 10 running, -g 1 gated" "only the owner"
scen loader-quote; sv loader "$LOADER_SH -c 'x'"; T=$(token); run switch rpi5-full "$T"; expect_stop "loader-line: a quote in the loader stops" "cannot match the boot loader installer"

# --- os_prefix values (GUARD os-prefix-value) ---
scen os-prefix-empty; T=$(token); sed -i 's|^os_prefix=.*|os_prefix=|' "$CFG" "$C/fw/config.txt"; run switch rpi5-full "$T"; expect_stop "os-prefix-value: empty" "bad os_prefix"
scen os-prefix-dotdot; T=$(token); sed -i 's|^os_prefix=.*|os_prefix=../outside/|' "$CFG" "$C/fw/config.txt"; mkdir -p "$C/outside"; echo "$CUR" > "$C/outside/system-link"; run switch rpi5-full "$T"; expect_stop "os-prefix-value: .." "bad os_prefix"
scen os-prefix-abs; T=$(token); sed -i 's|^os_prefix=.*|os_prefix=/abs/|' "$CFG" "$C/fw/config.txt"; mkdir -p "$C/fw/abs"; echo "$CUR" > "$C/fw/abs/system-link"; run switch rpi5-full "$T"; expect_stop "os-prefix-value: a leading /" "bad os_prefix"

# --- nix-env is a declared tool; the gated toplevel is a plain store path ---
scen tools-systemd-run; T=$(token); rm "$C/bin/systemd-run"; run switch rpi5-full "$T"; expect_stop "tools: systemd-run" "systemd-run not found"
scen tools-nix-env; T=$(token); rm "$C/bin/nix-env"; run switch rpi5-full "$T"; expect_stop "tools: nix-env" "nix-env not found"
scen top-path; NT=$C/elsewhere/nixos-system-rpi5; mksys "$NT"; cp "$TOP/bin/switch-to-configuration" "$NT/bin/"
sed -i '$d' "$C/build.txt"; echo "$NT" >> "$C/build.txt"; sv top_link "$NT"
T=$(token); run switch rpi5-full "$T"; expect_stop "top-path: the toplevel is outside the store" "not a plain store path: $NT"

# --- untagged stops ---
scen has-rc2; T=$(token); chmod 000 "$TOP/bin/switch-to-configuration"; run switch rpi5-full "$T"; chmod 755 "$TOP/bin/switch-to-configuration"; expect_stop "has: a grep error (exit 2) stops" "grep failed (2)"
scen empty-loader; sv loader ""; T=$(token); run switch rpi5-full "$T"; expect_stop "an empty boot loader installer stops" "no boot loader installer"
scen one-match-none; T=$(token); printf '#!/bin/sh\n' > "$CUR/bin/switch-to-configuration"; run switch rpi5-full "$T"; expect_stop "one-match: none" "expected one boot loader installer"
scen os-prefix-none; T=$(token); sed -i '/^os_prefix=/d' "$C/fw/config.txt"; run switch rpi5-full "$T"; expect_stop "os-prefix-count: none" "has 0 os_prefix lines"

# --- after activation: non-zero, no success line ---
scen post-current; T=$(token); echo act_no_current=1 > "$C/scenario"; run switch rpi5-full "$T"; expect_post_stop "post-current" "the running system is"
scen post-next-boot; T=$(token); echo act_wrong_next=1 > "$C/scenario"; run switch rpi5-full "$T"; expect_post_stop "post-next-boot" "the next boot"
scen post-config; T=$(token); echo act_edit_config=1 > "$C/scenario"; run switch rpi5-full "$T"; expect_post_stop "post-config" "config.txt changed"
scen post-head; T=$(token); echo "rev_moves_from=5" > "$C/scenario"; run switch rpi5-full "$T"; expect_post_stop "post-head" "HEAD moved during the switch"
# Under an accepted boot change, config.txt must be the gated system's generated one.
scen post-config-accepted act_edit_config=1; rm "$TOP/kernel"; ln -s "$S/$(h 6)-linux" "$TOP/kernel"; mkdir -p "$S/$(h 6)-linux"
T=$(token); accept_run "$T"; expect_post_stop "post-config-gated: an edit beyond the gated generated config.txt stops" "is not the gated system's generated"
scen act-exit act_rc=4; T=$(token); run switch rpi5-full "$T"; expect_post_stop "activate-exit: a failed activation unit stops" "the activation unit failed (4)"

# --- a new loader installer (Mythos defect 1) ---
scen loader-cfg-diff; newloader; T=$(token); run switch rpi5-full "$T"; expect_stop "boot: a new loader prints the generated config.txt diff" "+dtoverlay=gated"
scen loader-cfg-wrong; newloader; T=$(token); accept_run "$T"; expect_post_stop "post-config-gated: the new loader did not write its config.txt" "is not the gated system's generated"
scen loader-cfg-right; newloader; sv act_cfg "$CFG2"; T=$(token); accept_run "$T"; expect_switch "post-config-gated: the new loader wrote its config.txt"

# --- the nix stub checks its arguments (Mythos defect 7): each mutant must stop ---
mutant() {
  local name=$1 expr=$2 keep=$SHIPPED
  sed "$expr" "$keep" > "$W/mutant-$name.sh"; chmod +x "$W/mutant-$name.sh"
  if cmp -s "$keep" "$W/mutant-$name.sh"; then fail "mutant $name" "the mutation did not apply"; return; fi
  SHIPPED=$W/mutant-$name.sh; scen "mutant-$name"; SHIPPED=$keep
  T=$(token); run switch rpi5-full "$T"; expect_stop "nix argv: mutant $name stops" "unexpected nix argv"
}
mutant no-rev 's|?ref=HEAD&rev=$REV#|?ref=HEAD#|'
mutant other-installable 's|#nixosConfigurations\.$TARGET\.config|#nixosConfigurations.rpi5.config|'
mutant no-lock-flag 's|^TTL=(--no-update-lock-file |TTL=(|'
mutant no-ttl 's| --option narinfo-cache-negative-ttl 0||'
mutant eval-ifd 's|out=$(nix eval --raw --no-update-lock-file --option allow-import-from-derivation false|out=$(nix eval --raw --no-update-lock-file|'
mutant no-builders "s| --option builders ''||"

# --- usage ---
scen usage; run switch rpi5-full; expect_stop "usage: missing token" "usage"
scen usage-target; run plan rpi4; expect_stop "usage: bad target" "usage"

echo "failures: $fails"
[ "$fails" -eq 0 ]
