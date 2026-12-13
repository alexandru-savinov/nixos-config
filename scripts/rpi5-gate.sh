#!/run/current-system/sw/bin/bash -p
# rpi5-gate.sh: the Pi cache gate and switch, as one locked process.
#
#   scripts/rpi5-gate.sh plan <target>
#   scripts/rpi5-gate.sh switch <target> <token> [--accept-boot-change <hash>]
#
# <target> is rpi5 or rpi5-full. `plan` builds nothing: it prints the dry run and
# a token (the sha256 of the revision, the target and the sorted "will be built"
# list). Read the plan against rules 1 to 5 of docs/rpi5-switch-cache-check.md,
# then run `switch` with that token. `switch` repeats the plan, refuses a
# different token, fetches only what the plan fetches, holds GC roots for
# everything the build needs, builds only the planned derivations, confirms an
# empty plan, compares the boot surface, activates exactly the gated toplevel
# and checks the result. Only its last line, "switched to ...", means success.
#
# It evaluates only git+file://<checkout>?ref=HEAD&rev=<HEAD> of a clean
# checkout and takes no ref argument (hard gate 2, as ruled 2026-12-11).
# Run it as nixos. Only `switch` uses sudo, for the two activation commands.

# BEGIN CONSTANTS (the test replaces exactly these lines; nothing else differs)
GATE_ENV=/usr/bin/env
GATE_BASH=/run/current-system/sw/bin/bash
GATE_PATH=/run/wrappers/bin:/run/current-system/sw/bin
GATE_HOME=/home/nixos
CHECKOUT=/home/nixos/nixos-config
LOCK=/home/nixos/.rpi5-gate.lock
STORE=/nix/store
CURRENT=/run/current-system
BOOTED=/run/booted-system
PROFILE=/nix/var/nix/profiles/system
FIRMWARE=/boot/firmware
# END CONSTANTS

# Stage 1 runs under the shebang's `bash -p`, which reads no BASH_ENV or ENV and
# imports no functions, SHELLOPTS or BASHOPTS. It starts again with an empty
# environment, a fixed PATH and HOME, and no startup files. Nothing the caller
# exports (NIX_CONFIG, BASH_ENV, functions) reaches stage 2, which checks its own
# environment instead of trusting a flag.
if [ "${1:-}" != --stage2 ]; then
  case $- in *p*) ;; *) echo "STOP: run scripts/rpi5-gate.sh directly, not through another shell" >&2; exit 1 ;; esac # GUARD stage1-p
  exec "$GATE_ENV" -i HOME="$GATE_HOME" PATH="$GATE_PATH" "$GATE_BASH" --noprofile --norc "$0" --stage2 "$@"
fi
shift
set -euo pipefail
# Command substitutions keep errexit, so a failing step inside $( ) stops the run too.
shopt -s inherit_errexit
umask 077

die() { echo "STOP: $*" >&2; exit 1; }

# Stage 2 runs only in the environment stage 1 made.
# An inherited function arrives as a BASH_FUNC_* variable, so the name check covers it.
for v in $("$GATE_ENV" | sed 's/=.*//'); do
  case $v in HOME | PATH | PWD | SHLVL | _) ;; *) die "unexpected environment variable $v" ;; esac # GUARD env-names
done
[ "$HOME" = "$GATE_HOME" ] && [ "$PATH" = "$GATE_PATH" ] || die "HOME or PATH is not the fixed one" # GUARD env-values

for t in git nix nix-store nix-env systemd-run sudo flock sha256sum sort grep sed awk cmp cp diff readlink mkdir mktemp jq split wc cat tail find; do
  command -v "$t" > /dev/null || die "$t not found on the fixed PATH" # GUARD tools
done

usage() { echo "usage: rpi5-gate.sh plan <rpi5|rpi5-full> | switch <rpi5|rpi5-full> <token> [--accept-boot-change <hash>]" >&2; exit 2; }
CMD=${1:-}; TARGET=${2:-}
case $CMD in plan) [ $# -eq 2 ] || usage ;; switch) [ $# -eq 3 ] || [ $# -eq 5 ] || usage ;; *) usage ;; esac
case $TARGET in rpi5 | rpi5-full) ;; *) usage ;; esac
TOKEN=${3:-}; ACCEPT=
if [ $# -eq 5 ]; then [ "$4" = --accept-boot-change ] || usage; ACCEPT=$5; fi

# grep with its exit status kept honest: 0 match, 1 no match, anything else stops.
has() { local rc=0; grep "$@" || rc=$?; [ "$rc" -le 1 ] || die "grep failed ($rc)"; return "$rc"; }
H32='[0-9a-df-np-sv-z]{32}'
ok_path() { [[ $1 =~ ^$STORE/$H32-[A-Za-z0-9+._?=-]+$ ]] && [[ $1 != *.drv ]]; }

exec 9> "$LOCK"
flock -n 9 || die "another rpi5-gate.sh run holds $LOCK" # GUARD lock

TMP=$(mktemp -d "$GATE_HOME/.rpi5-gate.XXXXXX")
trap 'find "$TMP" -xdev -delete' EXIT

cd "$CHECKOUT"
# A failing git status must stop the run, not read as a clean tree: a function called
# in a || list runs without errexit, so the failure is checked explicitly.
tree() { local st; st=$(git status --porcelain) || die "git status failed"; [ -z "$st" ]; } # GUARD git-status
tree || die "the checkout is not clean" # GUARD clean-start
REV=$(git rev-parse HEAD)
[[ $REV =~ ^[0-9a-f]{40}$ ]] || die "bad revision $REV" # GUARD rev
FLAKE="git+file://$CHECKOUT?ref=HEAD&rev=$REV#nixosConfigurations.$TARGET.config.system.build"
TTL=(--no-update-lock-file --option narinfo-cache-positive-ttl 0 --option narinfo-cache-negative-ttl 0 --option allow-import-from-derivation false)

W1="evaluation warning: 'system' has been renamed to/replaced by 'stdenv.hostPlatform.system'"
W2="warning: ignoring the client-specified setting 'narinfo-cache-negative-ttl', because it is a restricted setting and you are not a trusted user"
W3="warning: ignoring the client-specified setting 'narinfo-cache-positive-ttl', because it is a restricted setting and you are not a trusted user"
# $1 file, $2 name: no error line, no warning outside the known three, nothing unbuildable.
check() {
  if has -n '^error' "$1"; then die "error in the $2 output"; fi # GUARD no-error
  has -E '^(evaluation )?warning' "$1" > "$TMP/w-$2" || :
  if has -vxF -e "$W1" -e "$W2" -e "$W3" "$TMP/w-$2"; then die "unknown warning in the $2 output"; fi # GUARD known-warnings
  if has -q "know how to build" "$1"; then die "unbuildable paths in the $2 output"; fi # GUARD buildable
}
# $1 name: dry run into $TMP/$1.txt, shown in full, checked.
dry() {
  local rc=0
  nix build --dry-run "${TTL[@]}" "$FLAKE.toplevel" > "$TMP/$1.txt" 2>&1 || rc=$?
  cat "$TMP/$1.txt"
  [ "$rc" -eq 0 ] || die "the $1 dry run exited $rc" # GUARD dry-exit
  check "$TMP/$1.txt" "$1"
}
# $1 name: the sorted "will be built" list of a dry run. Every line of that section
# must be a plain .drv line, so the list holds exactly as many as the header says,
# and as many as the lines naming a .drv anywhere outside the "will be fetched" section
# (a reworded header must not read as an empty list).
built_list() {
  local want got any
  awk '/will be built/ {f = 1; next} f && /^ / {print; next} {f = 0}' "$TMP/$1.txt" > "$TMP/s-$1"
  has -E "^ +$STORE/[^ ]+\.drv$" "$TMP/s-$1" > "$TMP/d-$1" || :
  sed 's/^ *//' "$TMP/d-$1" | sort > "$TMP/built-$1"
  if has -q '^this derivation will be built' "$TMP/$1.txt"; then want=1
  else want=$(sed -n 's/^these \([0-9][0-9]*\) derivations will be built.*/\1/p' "$TMP/$1.txt"); want=${want:-0}; fi
  got=$(wc -l < "$TMP/built-$1")
  any=$(awk '/will be fetched/ {f = 1; next} f && /^[ \t]/ {next} {f = 0; print}' "$TMP/$1.txt" | { has -c '\.drv' || :; })
  [ "$got" -eq "$want" ] && [ "$any" -eq "$want" ] || die "the $1 dry run lists $got derivations to build ($any lines name a .drv), its header says $want" # GUARD build-count
}
token() { { printf '%s\n%s\n' "$REV" "$TARGET"; cat "$TMP/built-$1"; } | sha256sum | sed 's/ .*//'; }

fb=$(nix config show fallback)
[ "$fb" = false ] || die "fallback is $fb" # GUARD fallback
dry plan
built_list plan
T=$(token plan)

if [ "$CMD" = plan ]; then
  echo "rev $REV, target $TARGET, fallback $fb, $(wc -l < "$TMP/built-plan") derivations to build"
  echo "Read the plan above against rules 1 to 5 of docs/rpi5-switch-cache-check.md. If it passes:"
  echo "  scripts/rpi5-gate.sh switch $TARGET $T"
  exit 0
fi

[ "$TOKEN" = "$T" ] || die "the plan changed since the token was made (token $T)" # GUARD token

# Fetch exactly the plan's "will be fetched" paths. nix-store --realise on a plain
# output path only substitutes it, and a path the cache no longer holds fails here.
awk '/will be fetched/ {f = 1; next} f && /^  / {print $1; next} {f = 0}' "$TMP/plan.txt" > "$TMP/fetch"
if has -q '^this path will be fetched' "$TMP/plan.txt"; then want=1
else want=$(sed -n 's/^these \([0-9][0-9]*\) paths will be fetched.*/\1/p' "$TMP/plan.txt"); want=${want:-0}; fi
got=$(wc -l < "$TMP/fetch")
[ "$got" -eq "$want" ] || die "the fetch list has $got paths, the plan says $want" # GUARD fetch-count
mapfile -t F < "$TMP/fetch"
for p in "${F[@]}"; do ok_path "$p" || die "not a plain store path: $p"; done # GUARD fetch-paths
mkdir "$TMP/roots"
if [ "${#F[@]}" -gt 0 ]; then
  nix-store --realise --add-root "$TMP/roots/fetched" --indirect "${F[@]}" > "$TMP/fetch.txt" 2>&1 || { cat "$TMP/fetch.txt"; die "the fetch failed"; } # GUARD fetch-exit
  cat "$TMP/fetch.txt"; check "$TMP/fetch.txt" fetch
fi

# Hold a GC root on every present path of the toplevel's derivation closure.
# $1 attribute, $2 name: evaluate it, its stderr checked like a dry run's.
ev() {
  local out rc=0
  out=$(nix eval --raw --no-update-lock-file --option allow-import-from-derivation false "$FLAKE.$1" 2> "$TMP/ev-$2.txt") || rc=$?
  cat "$TMP/ev-$2.txt" >&2
  [ "$rc" -eq 0 ] || die "evaluating $1 exited $rc" # GUARD eval-exit
  check "$TMP/ev-$2.txt" "eval-$2"
  printf '%s' "$out"
}
DRV=$(ev toplevel.drvPath drv)
[[ $DRV =~ ^$STORE/$H32-[A-Za-z0-9+._?=-]+\.drv$ ]] || die "bad derivation path $DRV" # GUARD drv
nix-store --query --requisites --include-outputs "$DRV" > "$TMP/closure"
: > "$TMP/present"
while IFS= read -r p; do
  case $p in *.drv) continue ;; esac
  ok_path "$p" || die "not a plain store path in the closure: $p" # GUARD closure-paths
  if [ -e "$p" ]; then printf '%s\n' "$p" >> "$TMP/present"; fi
done < "$TMP/closure"
split -l 500 -d -a 3 "$TMP/present" "$TMP/present-"
shopt -s nullglob
for c in "$TMP"/present-[0-9][0-9][0-9]; do
  mapfile -t P < "$c"
  nix-store --realise --add-root "$TMP/roots/in-${c##*-}" --indirect "${P[@]}" > /dev/null 2> "$TMP/root.txt" || { cat "$TMP/root.txt"; die "rooting the closure failed"; } # GUARD root-exit
  cat "$TMP/root.txt"; check "$TMP/root.txt" root
done
shopt -u nullglob

# Re-plan: nothing left to fetch, and the same build list the token covers.
dry replan
if has -q 'will be fetched' "$TMP/replan.txt"; then die "the re-plan still fetches"; fi # GUARD replan-fetch
built_list replan
cmp "$TMP/built-plan" "$TMP/built-replan" || die "the build list changed" # GUARD replan-list

# Build only the planned derivations, on this host.
rc=0
nix build --out-link "$TMP/roots/toplevel" --print-out-paths "${TTL[@]}" --option builders '' "$FLAKE.toplevel" > "$TMP/build.txt" 2>&1 || rc=$?
cat "$TMP/build.txt"
[ "$rc" -eq 0 ] || die "the build exited $rc" # GUARD build-exit
check "$TMP/build.txt" build
{ has -oE "^building '[^']*'" "$TMP/build.txt" || :; } | sed "s/^building '//; s/'\$//" > "$TMP/built"
if has -vxF -f "$TMP/built-plan" "$TMP/built"; then die "built a derivation that is not in the plan"; fi # GUARD build-list
TOP=$(readlink -e "$TMP/roots/toplevel")
[ "$TOP" = "$(tail -n 1 "$TMP/build.txt")" ] || die "the out-link is not the built toplevel" # GUARD top
ok_path "$TOP" || die "the gated toplevel is not a plain store path: $TOP" # GUARD top-path

dry confirm
if has -qE 'will be (built|fetched)' "$TMP/confirm.txt"; then die "the confirming dry run is not empty"; fi # GUARD confirm-empty

# Boot surface (docs/rpi5-switch-cache-check.md, "Boot surface").
CUR=$(readlink -e "$CURRENT"); BOOT=$(readlink -e "$BOOTED")
# The loader's generated config.txt of a system: switch-to-configuration -> the
# INSTALL_BOOTLOADER script -> install-firmware.sh -> config.txt, one match each.
one() {
  has -aoE "$1" "$2" > "$TMP/one" || :
  sort -u "$TMP/one" > "$TMP/one-u"
  [ "$(wc -l < "$TMP/one-u")" -eq 1 ] || die "expected one $3 in $2" # GUARD one-match
  cat "$TMP/one-u"
}
gen_config() {
  local i f
  i=$(one "$STORE/$H32-nixos-generations-builder\.sh" "$1/bin/switch-to-configuration" "boot loader installer")
  f=$(one "$STORE/$H32-install-firmware\.sh" "$i" "firmware installer")
  one "$STORE/$H32-config\.txt" "$f" "config.txt"
}
osp() {
  local n v
  n=$(has -c '^os_prefix=' "$1") || :
  [ "$n" = 1 ] || die "$1 has ${n:-no} os_prefix lines" # GUARD os-prefix-count
  v=$(sed -n 's/^os_prefix=//p' "$1")
  case $v in "" | /* | .. | ../* | */.. | */../*) die "$1 has a bad os_prefix: '$v'" ;; esac # GUARD os-prefix-value
  printf '%s\n' "$v"
}
LOADER=$(ev installBootLoader loader)
[ -n "$LOADER" ] || die "no boot loader installer"
# The whole line makeWrapper --set writes into switch-to-configuration, matched exactly
# (a substring would miss a dropped trailing flag or a shortened last argument).
case $LOADER in *"'"* | *$'\n'*) die "cannot match the boot loader installer exactly: $LOADER" ;; esac # GUARD loader-line
LOADER_LINE="export INSTALL_BOOTLOADER='$LOADER'"
if ! has -axqF -- "$LOADER_LINE" "$TOP/bin/switch-to-configuration"; then die "the gated system does not run its own loader"; fi # GUARD loader-gated
: > "$TMP/boot-diff"
note() { printf '%s\n' "$*" >> "$TMP/boot-diff"; }
# Condition 1: loader installer, bootspec, kernel, initrd, device trees, kernel parameters.
if ! has -axqF -- "$LOADER_LINE" "$CUR/bin/switch-to-configuration"; then note "loader installer: $LOADER is new"; fi
for f in kernel initrd dtbs; do
  a=; b=
  if [ -e "$CUR/$f" ]; then a=$(readlink -e "$CUR/$f"); fi
  if [ -e "$TOP/$f" ]; then b=$(readlink -e "$TOP/$f"); fi
  [ "$a" = "$b" ] || note "$f: ${a:-absent} -> ${b:-absent}"
done
diff --label running --label gated "$CUR/kernel-params" "$TOP/kernel-params" >> "$TMP/boot-diff" || [ $? -eq 1 ] || die "cannot compare kernel-params"
sed "s|$CUR|SYSTEM|g" "$CUR/boot.json" | jq -S 'del(."org.nixos.bootspec.v1".label)' > "$TMP/boot-running.json"
sed "s|$TOP|SYSTEM|g" "$TOP/boot.json" | jq -S 'del(."org.nixos.bootspec.v1".label)' > "$TMP/boot-gated.json"
diff -u --label boot.json-running --label boot.json-gated "$TMP/boot-running.json" "$TMP/boot-gated.json" >> "$TMP/boot-diff" || [ $? -eq 1 ] || die "cannot compare boot.json"
# Condition 2 (stricter than the ruling: the whole file, os_prefix included).
CFG_RUN=$(gen_config "$CUR")
diff --label config.txt-live --label config.txt-running-generated "$FIRMWARE/config.txt" "$CFG_RUN" >> "$TMP/boot-diff" || [ $? -eq 1 ] || die "cannot compare config.txt"
# What the gated loader will write: a new loader installer shows its config.txt change here.
CFG_TOP=$(gen_config "$TOP")
diff -u --label config.txt-running-generated --label config.txt-gated-generated "$CFG_RUN" "$CFG_TOP" >> "$TMP/boot-diff" || [ $? -eq 1 ] || die "cannot compare the generated config.txt files"
# Condition 3: the live os_prefix directory's system-link names the running system.
OSP=$(osp "$FIRMWARE/config.txt")
NEXT=$(cat "$FIRMWARE/$OSP/system-link")
[ "$NEXT" = "$CUR" ] || note "next boot ($OSP): $NEXT, not the running system $CUR"
[ "$CUR" = "$BOOT" ] || note "running system $CUR is not the booted one $BOOT"
ACCEPTED=
if [ -s "$TMP/boot-diff" ]; then
  echo "The boot surface changes:"; cat "$TMP/boot-diff"
  H=$(sha256sum "$TMP/boot-diff" | sed 's/ .*//')
  echo "boot change hash: $H"
  [ "$ACCEPT" = "$H" ] || die "the boot surface changes; only the owner may continue: switch $TARGET $TOKEN --accept-boot-change $H" # GUARD boot-change
  ACCEPTED=1
fi

# Last checks before activation, and the recovery line with N filled in.
G=$(readlink "$PROFILE")
[[ $G =~ ^(.*/)?system-([0-9]+)-link$ ]] || die "cannot read the system generation from $PROFILE ($G)" # GUARD generation
N=${BASH_REMATCH[2]}
# The recovery line must name the running system: a profile left on another generation
# (an earlier failed activation, a manual boot or test) would make it a no-op.
[ "$(readlink -e "$PROFILE")" = "$CUR" ] || die "the system profile ($G) is not the running system; restore it before switching" # GUARD profile-current
cp "$FIRMWARE/config.txt" "$TMP/config.txt.before"
tree || die "the checkout is no longer clean" # GUARD clean-end
[ "$(git rev-parse HEAD)" = "$REV" ] || die "HEAD moved" # GUARD head-end
echo "If activation fails, the owner restores generation $N for the next boot with:"
echo "  sudo nix-env -p $PROFILE --switch-generation $N && sudo $PROFILE-$N-link/bin/switch-to-configuration boot"

sudo nix-env -p "$PROFILE" --set "$TOP" < /dev/null
# Activate in a transient unit, as nixos-rebuild does, so a dropped session cannot stop it
# half-way. Only NIXOS_INSTALL_BOOTLOADER=0 is passed (nixos-rebuild switch passes it too);
# the switch-to-configuration wrapper sets LOCALE_ARCHIVE itself.
rc=0
sudo systemd-run -E NIXOS_INSTALL_BOOTLOADER=0 --collect --no-ask-password --pipe --quiet --wait --service-type=exec \
  --unit=rpi5-gate-switch-to-configuration "$TOP/bin/switch-to-configuration" switch < /dev/null || rc=$?
[ "$rc" -eq 0 ] || die "the activation unit failed ($rc); read /run/current-system before using the recovery line above" # GUARD activate-exit

# After activation.
x=$(readlink -e "$CURRENT")
[ "$x" = "$TOP" ] || die "the running system is $x, not $TOP" # GUARD post-current
OSP2=$(osp "$FIRMWARE/config.txt")
x=$(cat "$FIRMWARE/$OSP2/system-link")
[ "$x" = "$TOP" ] || die "the next boot ($OSP2) is $x, not $TOP" # GUARD post-next-boot
if [ -z "$ACCEPTED" ]; then
  cmp "$TMP/config.txt.before" "$FIRMWARE/config.txt" || die "config.txt changed although no boot change was accepted" # GUARD post-config
else
  cmp "$CFG_TOP" "$FIRMWARE/config.txt" || die "config.txt is not the gated system's generated one ($CFG_TOP)" # GUARD post-config-gated
fi
[ "$(git rev-parse HEAD)" = "$REV" ] || die "HEAD moved during the switch" # GUARD post-head
echo "switched to $TOP at $REV"
