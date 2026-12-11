# rpi5: check the cache before a switch

Run this on the Pi **before any command that can build a Pi system** (`<target>` is `rpi5` or `rpi5-full`): `nixos-rebuild build`, `nixos-rebuild switch`, `nixos-rebuild boot` or `nix build` of the toplevel. Do it every time the change touches the kernel, the firmware, `flake.lock` or the NixOS release. This dry run is the gate for that switch. Any CI check is informational only.

Whoever deploys, whether an agent or the owner, runs it on the Pi and reads the result before running anything else.

Every Pi build or switch line anywhere in this repo is subject to this gate; none is a standalone instruction. The bootstrap, install and deploy scripts refuse Pi targets, so a Pi is switched by hand from this runbook only.

**NixOS 26.11 upgrade:** do not switch `rpi5-full` to 26.11 until at least 48 hours after `sancta-choir` has actually switched to it.

## Why

The Pi cannot compile its own kernel and firmware within its memory and time budget. If the binary cache no longer holds the pinned kernel or firmware, a switch starts a multi-hour source build on the Pi. This happened in December 2026: the vendor cache evicted the 6.12.47 kernel and firmware. A `nixos-rebuild build` starts the same compile, so the check must come before it too.

A dry run on the Pi itself shows the real plan, for this store and these caches, before anything is built.

## Step

From the checkout you are about to deploy, on the Pi, with `<target>` set to the configuration you will switch (`rpi5` or `rpi5-full`):

```bash
sudo nix build --dry-run --no-update-lock-file \
  --option narinfo-cache-positive-ttl 0 \
  --option narinfo-cache-negative-ttl 0 \
  --option allow-import-from-derivation false \
  .#nixosConfigurations.<target>.config.system.build.toplevel
echo "exit: $?"
```

**On the Pi this command fails as written:** `sudo nix build` refuses the checkout, which `nixos` owns (libgit2 ownership). There, do not run it, and do not switch with `nixos-rebuild`. Run blocks 1-4, the switch and the clean-up in "Gate run without `sudo`" below instead. The command above applies only where `sudo nix build` works in the checkout.

**Same checkout, same revision, same target.** Gate and switch run in the same local checkout, with a clean tree (`git status --porcelain` empty), the same `git rev-parse HEAD` and the same `<target>`. Never switch a Pi from a `github:` ref. Record `git rev-parse HEAD` before the gate and check it again just before the switch.

What each part does:
- **`sudo`** uses the same privilege as a `sudo nixos-rebuild switch`, and makes the Nix daemon honour the options.
- **The two TTL options** make Nix ask the caches again instead of reusing remembered answers, so a recent eviction shows up.
- **`allow-import-from-derivation false`** stops evaluation from building anything.
- **`--no-update-lock-file`** stops Nix from changing the `flake.lock` you reviewed. If Nix reports that it needs to update the lock file, stop: the checkout is not the one you reviewed.

## Reading the result

Nix prints up to three lists:
- `these N paths will be fetched`: downloads from a cache. These are fine.
- `these N derivations will be built`: local builds. Check every entry against the rules below.
- `don't know how to build these paths`: always a STOP.

**Stop and do not switch** if any of these happens:
1. The exit code is not 0, or Nix prints any `error:` line.
2. Nix prints any `warning:` line that is not exactly identical to a line in the known-warnings list below, for example an unreachable substituter or an ignored setting. The two "ignored setting" lines for the TTL options are known only under the condition in "Gate run without `sudo`".
3. A "don't know how to build these paths" list appears.
4. The "will be built" list has **any kernel, firmware or device-tree derivation**. The names below are examples only, not a complete list:
   - kernel: `linux_rpi`, `linux-rpi`, `linux-config-`, `linux-6.`;
   - firmware: `raspberrypi-firmware`, `raspberrypi-wireless-firmware`, `firmware-nonfree`, `linux-firmware`, `bluez-firmware`, `sof-firmware`, `alsa-firmware`, `zd1211-firmware`, `intel2200BGFirmware`, and the aggregate `firmware` derivation;
   - device tree: `dtbs`, `device-tree-overlays`.

   The packaging steps in "Packaging of fetched kernel and firmware" below are the only exception, and only under the condition stated there. The kernel derivation itself (for example `linux_rpi-bcm2712-6.12.47-stable_20250916`, with no `-modules` suffix) and every vendor firmware package are never an exception.
5. The "will be built" list has **any entry not on the expected list below**, including any entry you cannot classify.

### Known warnings

**Status: captured on the Pi.** The first gate run on the Pi was on 2026-12-11, at `23e954d`, as the `nixos` user. It printed the evaluation warning below and the two "not a trusted user" lines in the next subsection, and no other `warning:` line.

A warning line may be ignored only if it is **exactly identical** to this line. Nothing in it is a pattern or a placeholder:

```text
evaluation warning: 'system' has been renamed to/replaced by 'stdenv.hostPlatform.system'
```

Every other `warning:` line is a STOP, including any substituter warning and this message with any character changed, except the two lines in the next subsection, under the condition stated there. A line not listed here is added only through a reviewed PR.

#### Gate run without `sudo`: the TTL options are ignored

In the checkout on the Pi, which the `nixos` user owns, `sudo nix build` fails because libgit2 refuses a checkout that root does not own. So the gate runs as `nixos`, which is not in `trusted-users` (only `root` is). The Nix daemon then ignores the two TTL options and prints these two lines, each possibly several times. They are known only when the gate runs without `sudo`, and only if each line is **exactly identical** to one of these:

```text
warning: ignoring the client-specified setting 'narinfo-cache-negative-ttl', because it is a restricted setting and you are not a trusted user
warning: ignoring the client-specified setting 'narinfo-cache-positive-ttl', because it is a restricted setting and you are not a trusted user
```

These lines mean the dry run used the daemon's remembered cache answers: a "present" answer is reused for up to 30 days (`narinfo-cache-positive-ttl` 2592000 on the Pi). A path evicted from the cache since then can still show as "will be fetched". `fallback false` does not change that: Nix 2.31 treats a vanished substitute as unavailable and builds the path from source if it has its derivation. So when these lines appear, the dry run alone does not clear the gate. Nothing may be built until every path the build needs is on the Pi and held by a GC root.

**How to run the blocks.** Paste each block whole into a terminal on the Pi, as `nixos`.
- **Failure ends the gate.** Each block is one `bash -euo pipefail` run. The first command that fails ends the block, and so does the gate. Only a block's last line, `PASS …`, means that block passed.
- **Same target everywhere.** Set `TARGET` on the first line of every block, including the switch and the clean-up, to the configuration you will switch: `rpi5` or `rpi5-full`. Use the same value each time.
- **Read every line.** Never filter or quiet the output; read every line against the rules in "Reading the result".
- **Where a run lives.** A run's files and GC roots live in `~/gate-roots/<rev>-<target>`, outside the checkout.
- **One run at a time.** `~/gate-roots/ACTIVE` names the one active run. Every block holds `~/gate-roots/.lock` while it runs, and refuses to work on a run that `ACTIVE` does not name.
- **Never remove another run's directory.** The clean-up block removes only its own run.
- **Builds come from the recorded revision.** Every evaluation and build uses `git+file://$HOME/nixos-config?rev=<rev>`, the revision recorded in block 1, not the working tree. Each block also checks that the checkout is still clean and at that revision.

**Block 1: plan.**

```bash
bash -euo pipefail <<'GATE'
TARGET=rpi5-full
case $TARGET in rpi5|rpi5-full) ;; *) echo "STOP: bad target"; exit 1 ;; esac
mkdir -p ~/gate-roots; exec 9> ~/gate-roots/.lock; flock -n 9 || { echo "STOP: another gate block is running"; exit 1; }
[ ! -e ~/gate-roots/ACTIVE ] || { echo "STOP: run $(cat ~/gate-roots/ACTIVE) is active; finish it or clean it up first"; exit 1; }
cd ~/nixos-config
st=$(git status --porcelain); [ -z "$st" ] || { echo "STOP: the tree is not clean"; exit 1; }
REV=$(git rev-parse HEAD); [ -n "$REV" ]; K=~/gate-roots/$REV-$TARGET
[ ! -e "$K" ] || { echo "STOP: $K exists; ask before removing it"; exit 1; }
mkdir "$K"; printf '%s\n' "$K" > ~/gate-roots/ACTIVE
printf '%s\n' "$REV" > "$K/rev"; printf '%s\n' "$TARGET" > "$K/target"
fb=$(nix config show fallback); printf '%s\n' "$fb" > "$K/fallback"
[ "$fb" = false ] || { echo "STOP: fallback is $fb"; exit 1; }
rc=0; nix build --dry-run --no-update-lock-file \
  --option narinfo-cache-positive-ttl 0 --option narinfo-cache-negative-ttl 0 \
  --option allow-import-from-derivation false \
  "git+file://$HOME/nixos-config?rev=$REV#nixosConfigurations.$TARGET.config.system.build.toplevel" > "$K/plan.txt" 2>&1 || rc=$?
cat "$K/plan.txt"; echo "exit: $rc, $(wc -c < "$K/plan.txt") bytes"
[ "$rc" -eq 0 ] || { echo "STOP: nonzero exit"; exit 1; }
echo "PASS block 1: rev $REV, target $TARGET, fallback $fb; now read plan.txt against every rule"
GATE
```

Read the plan against every STOP rule in "Reading the result" before going on. If any block stops, the run is over: run the clean-up block below, then start again at block 1.

**Block 2: fetch, then hold everything the build needs.** It fetches only the "will be fetched" paths. `nix-store --realise` on a plain output path only substitutes it; it never builds, even when it knows the derivation, and a path the cache no longer holds fails here. Every path is checked before anything runs: each must be a canonical store path that is not a `.drv`, or the whole run stops. Then every path that is now in the store and belongs to the toplevel's derivation closure gets a GC root. From here until the switch or the clean-up, the daily garbage collection cannot remove anything the build needs. The only things left to build are the derivations in the plan's "will be built" list.

```bash
bash -euo pipefail <<'GATE'
TARGET=rpi5-full
exec 9> ~/gate-roots/.lock; flock -n 9 || { echo "STOP: another gate block is running"; exit 1; }
cd ~/nixos-config
st=$(git status --porcelain); [ -z "$st" ] || { echo "STOP: the tree is not clean"; exit 1; }
REV=$(git rev-parse HEAD); [ -n "$REV" ]; K=~/gate-roots/$REV-$TARGET
a=$(cat ~/gate-roots/ACTIVE); r=$(cat "$K/rev"); t=$(cat "$K/target")
[ "$a" = "$K" ] && [ "$r" = "$REV" ] && [ "$t" = "$TARGET" ] || { echo "STOP: not the active run"; exit 1; }
has() { local rc=0; grep "$@" || rc=$?; [ "$rc" -le 1 ] || { echo "STOP: grep failed ($rc)"; exit 1; }; return "$rc"; }
ok_path() { [[ $1 =~ ^/nix/store/[0-9a-df-np-sv-z]{32}-[A-Za-z0-9+._?=-]+$ ]] && [[ $1 != *.drv ]]; }
awk '/will be fetched/ {f = 1; next} f && /^  / {print $1; next} {f = 0}' "$K/plan.txt" > "$K/fetch.txt"
if has -q '^this path will be fetched' "$K/plan.txt"; then want=1
else want=$(sed -n 's/^these \([0-9][0-9]*\) paths will be fetched.*/\1/p' "$K/plan.txt"); want=${want:-0}; fi
got=$(wc -l < "$K/fetch.txt"); [ "$got" -eq "$want" ] || { echo "STOP: fetch list has $got paths, the plan says $want"; exit 1; }
while IFS= read -r p; do ok_path "$p" || { echo "STOP: not a plain store path: $p"; exit 1; }; done < "$K/fetch.txt"
mapfile -t F < "$K/fetch.txt"
for p in "${F[@]}"; do ok_path "$p" || { echo "STOP: not a plain store path: $p"; exit 1; }; done
if [ "${#F[@]}" -gt 0 ]; then nix-store --realise --add-root "$K/fetched" --indirect "${F[@]}"; fi
DRV=$(nix eval --raw --no-update-lock-file --option allow-import-from-derivation false \
  "git+file://$HOME/nixos-config?rev=$REV#nixosConfigurations.$TARGET.config.system.build.toplevel.drvPath")
[ -n "$DRV" ]; printf '%s\n' "$DRV" > "$K/drv"
nix-store --query --requisites --include-outputs "$DRV" > "$K/closure.txt"
: > "$K/present.txt"
while IFS= read -r p; do
  case $p in *.drv) continue ;; esac
  ok_path "$p" || { echo "STOP: not a plain store path: $p"; exit 1; }
  if [ -e "$p" ]; then printf '%s\n' "$p" >> "$K/present.txt"; fi
done < "$K/closure.txt"
split -l 500 -d -a 3 "$K/present.txt" "$K/present-"
shopt -s nullglob
for c in "$K"/present-[0-9][0-9][0-9]; do
  mapfile -t P < "$c"
  for p in "${P[@]}"; do ok_path "$p" || { echo "STOP: not a plain store path: $p"; exit 1; }; done
  nix-store --realise --add-root "$K/in-${c##*-}" --indirect "${P[@]}" > /dev/null
done
echo "PASS block 2: fetched ${#F[@]} of $want, rooted $(wc -l < "$K/present.txt") present paths"
GATE
```

`nix-store --realise` prints every path it fetches. Read its output against the rules: no `error:` line, and no `warning:` line outside "Known warnings".

**Block 3: re-plan, then build only the planned derivations.** The re-plan must have nothing left to fetch, and exactly the plan's build list, which rules 4 and 5 have already passed. The build uses no remote builders: Nix 2.31 accepts an empty `builders` from a user who is not trusted. Every `building '…'` line it prints is checked against the plan's list. Do not use `--max-jobs 0`: the toplevel always needs its small local builds (18 on 2026-12-11), so the build would always fail.

```bash
bash -euo pipefail <<'GATE'
TARGET=rpi5-full
exec 9> ~/gate-roots/.lock; flock -n 9 || { echo "STOP: another gate block is running"; exit 1; }
cd ~/nixos-config
st=$(git status --porcelain); [ -z "$st" ] || { echo "STOP: the tree is not clean"; exit 1; }
REV=$(git rev-parse HEAD); [ -n "$REV" ]; K=~/gate-roots/$REV-$TARGET
a=$(cat ~/gate-roots/ACTIVE); r=$(cat "$K/rev"); t=$(cat "$K/target")
[ "$a" = "$K" ] && [ "$r" = "$REV" ] && [ "$t" = "$TARGET" ] || { echo "STOP: not the active run"; exit 1; }
has() { local rc=0; grep "$@" || rc=$?; [ "$rc" -le 1 ] || { echo "STOP: grep failed ($rc)"; exit 1; }; return "$rc"; }
W1="evaluation warning: 'system' has been renamed to/replaced by 'stdenv.hostPlatform.system'"
W2="warning: ignoring the client-specified setting 'narinfo-cache-negative-ttl', because it is a restricted setting and you are not a trusted user"
W3="warning: ignoring the client-specified setting 'narinfo-cache-positive-ttl', because it is a restricted setting and you are not a trusted user"
check() { # $1 file, $2 name: refuse errors, unknown warnings and an unbuildable list
  if has -n '^error' "$1"; then echo "STOP: error in $1"; exit 1; fi
  rm -f "$K/w-$2"; has -E '^(evaluation )?warning' "$1" > "$K/w-$2" || :
  if has -vxF -e "$W1" -e "$W2" -e "$W3" "$K/w-$2"; then echo "STOP: unknown warning in $1"; exit 1; fi
  if has -q 'know how to build' "$1"; then echo "STOP: unbuildable paths in $1"; exit 1; fi
}
TL="git+file://$HOME/nixos-config?rev=$REV#nixosConfigurations.$TARGET.config.system.build.toplevel"
rc=0; nix build --dry-run --no-update-lock-file \
  --option narinfo-cache-positive-ttl 0 --option narinfo-cache-negative-ttl 0 \
  --option allow-import-from-derivation false "$TL" > "$K/replan.txt" 2>&1 || rc=$?
cat "$K/replan.txt"; echo "exit: $rc, $(wc -c < "$K/replan.txt") bytes"
[ "$rc" -eq 0 ] || { echo "STOP: nonzero exit"; exit 1; }
check "$K/plan.txt" plan; check "$K/replan.txt" replan
if has -q 'will be fetched' "$K/replan.txt"; then echo "STOP: still something to fetch"; exit 1; fi
rm -f "$K/d-plan" "$K/d-replan"
has -E '^ +/nix/store/[^ ]+\.drv$' "$K/plan.txt" > "$K/d-plan" || :
has -E '^ +/nix/store/[^ ]+\.drv$' "$K/replan.txt" > "$K/d-replan" || :
sort "$K/d-plan" > "$K/built-plan.txt"; sort "$K/d-replan" > "$K/built-replan.txt"
cmp "$K/built-plan.txt" "$K/built-replan.txt" || { echo "STOP: the build list changed"; exit 1; }
sed 's/^ *//' "$K/built-plan.txt" > "$K/allowed.txt"
rc=0; nix build --out-link "$K/toplevel" --print-out-paths --no-update-lock-file \
  --option narinfo-cache-positive-ttl 0 --option narinfo-cache-negative-ttl 0 \
  --option allow-import-from-derivation false --option builders '' "$TL" > "$K/build.txt" 2>&1 || rc=$?
cat "$K/build.txt"; echo "exit: $rc"
[ "$rc" -eq 0 ] || { echo "STOP: nonzero exit"; exit 1; }
check "$K/build.txt" build
sed -n "s/^building '\(\/nix\/store\/[^']*\.drv\)'.*/\1/p" "$K/build.txt" > "$K/built.txt"
if has -vxF -f "$K/allowed.txt" "$K/built.txt"; then echo "STOP: built something not in the plan"; exit 1; fi
echo "PASS block 3: built $(wc -l < "$K/built.txt") of $(wc -l < "$K/allowed.txt") planned derivations"
GATE
```

**Block 4: confirm, compare the boot surface, write the receipt.** The third dry run carries every STOP rule and must have nothing to build or fetch. The boot surface of the gated system is then compared with the running system's:
- the bootspec `boot.json`, with each system's own path and the label left out;
- `kernel-params`;
- the `kernel`, `kernel-modules`, `initrd`, `dtbs` and `firmware` links;
- the boot loader installer, which carries the firmware set and the generated `config.txt`.

It also reads the Pi's next-boot selection. `/boot/firmware/config.txt` must have exactly one `os_prefix=` line, and that directory's `system-link` must name the running system, which must also be the booted one.

Any difference is a STOP, with a question to the owner, even when every path came from a cache. A link that exists in only one of the two systems is a difference too. The receipt records all of these, and the switch checks them again.

```bash
bash -euo pipefail <<'GATE'
TARGET=rpi5-full
exec 9> ~/gate-roots/.lock; flock -n 9 || { echo "STOP: another gate block is running"; exit 1; }
cd ~/nixos-config
st=$(git status --porcelain); [ -z "$st" ] || { echo "STOP: the tree is not clean"; exit 1; }
REV=$(git rev-parse HEAD); [ -n "$REV" ]; K=~/gate-roots/$REV-$TARGET
a=$(cat ~/gate-roots/ACTIVE); r=$(cat "$K/rev"); t=$(cat "$K/target")
[ "$a" = "$K" ] && [ "$r" = "$REV" ] && [ "$t" = "$TARGET" ] || { echo "STOP: not the active run"; exit 1; }
has() { local rc=0; grep "$@" || rc=$?; [ "$rc" -le 1 ] || { echo "STOP: grep failed ($rc)"; exit 1; }; return "$rc"; }
W1="evaluation warning: 'system' has been renamed to/replaced by 'stdenv.hostPlatform.system'"
W2="warning: ignoring the client-specified setting 'narinfo-cache-negative-ttl', because it is a restricted setting and you are not a trusted user"
W3="warning: ignoring the client-specified setting 'narinfo-cache-positive-ttl', because it is a restricted setting and you are not a trusted user"
FL="git+file://$HOME/nixos-config?rev=$REV#nixosConfigurations.$TARGET.config.system.build"
rc=0; nix build --dry-run --no-update-lock-file \
  --option narinfo-cache-positive-ttl 0 --option narinfo-cache-negative-ttl 0 \
  --option allow-import-from-derivation false "$FL.toplevel" > "$K/confirm.txt" 2>&1 || rc=$?
cat "$K/confirm.txt"; echo "exit: $rc, $(wc -c < "$K/confirm.txt") bytes"
[ "$rc" -eq 0 ] || { echo "STOP: nonzero exit"; exit 1; }
if has -n '^error' "$K/confirm.txt"; then echo "STOP: error"; exit 1; fi
rm -f "$K/w-confirm"; has -E '^(evaluation )?warning' "$K/confirm.txt" > "$K/w-confirm" || :
if has -vxF -e "$W1" -e "$W2" -e "$W3" "$K/w-confirm"; then echo "STOP: unknown warning"; exit 1; fi
if has -qE 'will be (built|fetched)|know how to build' "$K/confirm.txt"; then echo "STOP: the plan is not empty"; exit 1; fi
TOP=$(readlink -e "$K/toplevel"); BUILT=$(tail -n 1 "$K/build.txt")
[ -n "$TOP" ] && [ "$TOP" = "$BUILT" ] || { echo "STOP: the out-link is not the built toplevel"; exit 1; }
CUR=$(readlink -e /run/current-system); BOOTED=$(readlink -e /run/booted-system)
[ -n "$CUR" ] && [ "$CUR" = "$BOOTED" ] || { echo "STOP: the running system $CUR is not the booted one $BOOTED"; exit 1; }
n=$(grep -c '^os_prefix=' /boot/firmware/config.txt) || [ "$n" = 0 ]
[ "$n" = 1 ] || { echo "STOP: config.txt has $n os_prefix lines"; exit 1; }
OSP=$(sed -n 's/^os_prefix=//p' /boot/firmware/config.txt); NEXT=$(cat "/boot/firmware/$OSP/system-link")
[ -n "$NEXT" ] && [ "$NEXT" = "$CUR" ] || { echo "STOP: the next boot ($OSP: $NEXT) is not the running system"; exit 1; }
CFG=$(sha256sum /boot/firmware/config.txt); CFG=${CFG%% *}
same=yes
for f in kernel kernel-modules initrd dtbs firmware; do
  if [ -e "$CUR/$f" ] && [ -e "$TOP/$f" ]; then
    x=$(readlink -e "$CUR/$f"); y=$(readlink -e "$TOP/$f")
    if [ -n "$x" ] && [ "$x" = "$y" ]; then echo "same $f"; else echo "DIFFERENT $f: $x -> $y"; same=no; fi
  elif [ ! -e "$CUR/$f" ] && [ ! -e "$TOP/$f" ]; then echo "absent in both: $f"
  else echo "DIFFERENT $f: present in only one system"; same=no; fi
done
if cmp "$CUR/kernel-params" "$TOP/kernel-params"; then echo "same kernel-params"; else echo "DIFFERENT kernel-params"; same=no; fi
sed "s|$CUR|SYSTEM|g" "$CUR/boot.json" | jq -S 'del(."org.nixos.bootspec.v1".label)' > "$K/boot-current.json"
sed "s|$TOP|SYSTEM|g" "$TOP/boot.json" | jq -S 'del(."org.nixos.bootspec.v1".label)' > "$K/boot-gated.json"
if cmp "$K/boot-current.json" "$K/boot-gated.json"; then echo "same boot.json"; else echo "DIFFERENT boot.json"; same=no; fi
LOADER=$(nix eval --raw --no-update-lock-file --option allow-import-from-derivation false "$FL.installBootLoader")
[ -n "$LOADER" ]
if ! has -aqF -- "$LOADER" "$TOP/bin/switch-to-configuration"; then echo "STOP: the loader is not the gated one"; exit 1; fi
if has -aqF -- "$LOADER" "$CUR/bin/switch-to-configuration"; then echo "same boot loader installer"; else echo "DIFFERENT boot loader installer: $LOADER"; same=no; fi
[ "$same" = yes ] || { echo "STOP: the boot surface changes; ask the owner"; exit 1; }
GEN=$(readlink /nix/var/nix/profiles/system); [ -n "$GEN" ]
printf 'rev=%s\ntarget=%s\ntop=%s\ncurrent=%s\nos_prefix=%s\nnext_boot=%s\nconfig_txt=%s\nprofile=%s\n' \
  "$REV" "$TARGET" "$TOP" "$CUR" "$OSP" "$NEXT" "$CFG" "$GEN" > "$K/receipt"
cat "$K/receipt"
echo "PASS block 4: the gate passed for $TOP"
GATE
```

**The switch that goes with this gate.** It activates exactly the gated toplevel. It evaluates and builds nothing, and it does not use `nixos-rebuild`, which would evaluate again and build its own helper. Before it changes anything, it checks again everything the receipt recorded:
- the revision, the clean tree, the active run and the out-link;
- the running and booted system;
- the profile generation;
- `config.txt` and the next-boot selection.

```bash
bash -euo pipefail <<'GATE'
TARGET=rpi5-full
exec 9> ~/gate-roots/.lock; flock -n 9 || { echo "STOP: another gate block is running"; exit 1; }
cd ~/nixos-config
st=$(git status --porcelain); [ -z "$st" ] || { echo "STOP: the tree is not clean"; exit 1; }
REV=$(git rev-parse HEAD); [ -n "$REV" ]; K=~/gate-roots/$REV-$TARGET
a=$(cat ~/gate-roots/ACTIVE); [ "$a" = "$K" ] || { echo "STOP: not the active run"; exit 1; }
v() { local x; x=$(sed -n "s/^$1=//p" "$K/receipt"); [ -n "$x" ] || { echo "STOP: no $1 in the receipt" >&2; exit 1; }; printf '%s' "$x"; }
[ "$(v rev)" = "$REV" ] && [ "$(v target)" = "$TARGET" ] || { echo "STOP: the receipt is for another run"; exit 1; }
TOP=$(v top); CUR=$(v current); OSP=$(v os_prefix); CFG=$(v config_txt); GEN=$(v profile)
x=$(readlink -e "$K/toplevel"); [ "$x" = "$TOP" ] || { echo "STOP: the out-link moved"; exit 1; }
x=$(readlink -e /run/current-system); y=$(readlink -e /run/booted-system)
[ "$x" = "$CUR" ] && [ "$y" = "$CUR" ] || { echo "STOP: the running or booted system changed"; exit 1; }
x=$(readlink /nix/var/nix/profiles/system); [ "$x" = "$GEN" ] || { echo "STOP: the system profile moved"; exit 1; }
x=$(sha256sum /boot/firmware/config.txt); [ "${x%% *}" = "$CFG" ] || { echo "STOP: config.txt changed"; exit 1; }
x=$(cat "/boot/firmware/$OSP/system-link"); [ "$x" = "$CUR" ] || { echo "STOP: the next boot changed"; exit 1; }
echo "previous: $GEN -> $CUR (next boot via $OSP)"
sudo nix-env -p /nix/var/nix/profiles/system --set "$TOP" < /dev/null
sudo "$TOP/bin/switch-to-configuration" switch < /dev/null
x=$(readlink -e /run/current-system); [ "$x" = "$TOP" ] || { echo "STOP: the running system is not $TOP"; exit 1; }
x=$(cat "/boot/firmware/$OSP/system-link"); [ "$x" = "$TOP" ] || { echo "STOP: the next boot is $x, not $TOP"; exit 1; }
x=$(git rev-parse HEAD); [ "$x" = "$REV" ] || { echo "STOP: HEAD moved"; exit 1; }
echo "switched to $TOP at $REV; the next boot selects it"
GATE
```

Only the final `switched to …` line means success. Never switch with `sudo nixos-rebuild switch` after a gate run without `sudo`: root evaluates that switch, which is a different evaluation from the one this gate checked.

**If the switch fails.** Report the last line it printed at once. The receipt names the previous profile generation (`profile=`) and the system that was running (`current=`). The Pi's next boot is whatever the `system-link` file names, in the directory that `config.txt`'s `os_prefix=` points to. Read it, without changing anything:

```bash
cat ~/gate-roots/<rev>-<target>/receipt
p=$(sed -n 's/^os_prefix=//p' /boot/firmware/config.txt); echo "next boot: $p -> $(cat "/boot/firmware/$p/system-link")"
readlink /nix/var/nix/profiles/system
```

There are three outcomes:
- **The next boot names the gated toplevel, but the running system is the old one.** A reboot would start the gated system.
- **The next boot names the receipt's `current=`.** A reboot would start the old system. The profile may still point at the new generation.
- **Anything else.** STOP, and ask the owner.

To make the previous generation the profile and the boot default again, take the number `N` from the receipt's `profile=system-N-link`. Only the owner runs these:

```bash
sudo nix-env -p /nix/var/nix/profiles/system --switch-generation N
sudo /nix/var/nix/profiles/system/bin/switch-to-configuration boot
```

Then read the next-boot line again: it must name the receipt's `current=`. `boot` changes the boot default and the profile, not the running system.

**Clean-up.** After a successful switch the system profile holds the toplevel, so the run's directory and roots can go. Run the same block for an abandoned run, or one that stopped: its roots otherwise keep its downloads on the Pi. It removes only the run that `ACTIVE` names, and only when that is this revision and target:

```bash
bash -euo pipefail <<'GATE'
TARGET=rpi5-full
exec 9> ~/gate-roots/.lock; flock -n 9 || { echo "STOP: another gate block is running"; exit 1; }
cd ~/nixos-config
REV=$(git rev-parse HEAD); [ -n "$REV" ]; K=~/gate-roots/$REV-$TARGET
a=$(cat ~/gate-roots/ACTIVE); [ "$a" = "$K" ] || { echo "STOP: ACTIVE names $a, not this run"; exit 1; }
find "$K" -xdev -delete; rm -f ~/gate-roots/ACTIVE
echo "PASS clean-up: removed $K"
GATE
```

A gate run is valid only for the revision and target it ran at. Any change to HEAD, including a merge that changes this runbook, means blocks 1-4 run again at the new HEAD before a switch.

With `sudo`, these two lines must not appear. If they appear on a `sudo` run, it is a STOP.

### Expected local builds

Only these may appear in "will be built": small files generated from this configuration, plus the conditional packaging entries in the next section. Match on the name after the store hash:
- `nixos-system-rpi5-…` (the toplevel itself);
- `etc`, `etc-*` and files under `/etc` such as `*.conf`, `*.service`, `*.timer`, `*.socket`, `*.target`, `*.path`, `*.mount`;
- `system-units`, `user-units`, `unit-*`;
- `system-path`, `user-environment`, `activate`, `X-Restart-Triggers-*`;
- `boot.json`, `extlinux-conf-builder*`, `nixos-generate-config*`;
- other `initrd-*` entries that do not name a kernel, such as `initrd-units` or `initrd-fsinfo`: small files assembled for the initrd, always expected;
- the packaging entries in the next section (`<kernel>-modules`, `<kernel>-modules-shrunk`, `initrd-<kernel>`, `<firmware package>-zstd`), only under the condition stated there. A `-zstd` entry never passes on its own: the aggregate `firmware` comes with it and stays a STOP.

Anything else counts as unexpected: stop and ask before switching. This includes a package name, a compiler, a library, or a build list much longer than the last good run. A false stop costs one question; a wrong switch costs hours of source builds on the Pi.

### Packaging of fetched kernel and firmware

These entries repackage a kernel or firmware package that is already fetched or already on the Pi. They are never in a cache, so Nix builds them locally whenever their input changes:
- `<kernel>-modules`, for example `linux_rpi-bcm2712-6.12.47-stable_20250916-modules`: the kernel's modules gathered into one tree;
- `<kernel>-modules-shrunk`: a filtered copy of those modules;
- `initrd-<kernel>`, for example `initrd-linux_rpi-bcm2712-6.12.47-stable_20250916`;
- `<firmware package>-zstd`, for example `raspberrypi-wireless-firmware-2025-10-02-zstd`: a compressed copy of that firmware package.

The base is the name without the suffix or the `initrd-` prefix, for example `linux_rpi-bcm2712-6.12.47-stable_20250916` or `raspberrypi-wireless-firmware-2025-10-02`. Such an entry is allowed **only when its base is not in "will be built"**, that is, the base is fetched or already on the Pi. If the base is in "will be built", it is a kernel or firmware build and rule 4 stops the switch. The kernel derivation itself is never a packaging entry.

When a `-zstd` entry is built, the aggregate `firmware` derivation is in the same list, because the aggregate is assembled from the compressed copies. The aggregate stays a STOP, as described next: a `-zstd` entry is not a vendor cache miss, but the switch still waits for the owner.

### Vendor cache miss or the aggregate `firmware`

The aggregate `firmware` derivation combines the individual firmware packages into the one directory the system loads. It disables substitutes, so Nix always builds it locally when it is not already in the Pi's store, even when every vendor package is cached. Tell the two cases apart:
- **Vendor cache miss:** a vendor package, such as `raspberrypi-firmware-…`, `firmware-nonfree-…` or a `linux_rpi-…` kernel, is in "will be built". The fix is a pin move to a vendor revision whose kernel and firmware are cached (see the vendor cache issue).
- **Aggregate only:** the only firmware entries in "will be built" are the aggregate `firmware` and `-zstd` packaging entries whose base is not in the list, and no vendor firmware package or kernel is in "will be built" (each is fetched or already on the Pi). A pin move does not clear this STOP, because the aggregate is built locally on any pin. Stop and ask the owner before switching.

In both cases, do not build on the Pi.
