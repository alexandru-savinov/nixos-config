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

**Same checkout, same revision, same target.** Gate and switch run in the same local checkout, with a clean tree (`git status --porcelain` empty), the same `git rev-parse HEAD` and the same `<target>`. Never switch a Pi from a `github:` ref. Record `git rev-parse HEAD` before the gate and check it again just before the switch.

What each part does:
- **`sudo`** uses the same privilege as a `sudo nixos-rebuild switch`, and makes the Nix daemon honour the options. Where `sudo nix build` cannot run, see "Gate run without `sudo`" below: that gate run has its own switch command.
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

These lines mean the dry run used the daemon's remembered cache answers: a "present" answer is reused for up to 30 days (`narinfo-cache-positive-ttl` 2592000 on the Pi). A path evicted from the cache since then can still show as "will be fetched". `fallback false` does not change that: Nix 2.31 treats a vanished substitute as unavailable and builds the path from source if it has its derivation. So when these lines appear, the dry run alone does not clear the gate, and nothing may be built until every "will be fetched" path is actually on the Pi.

Run every step as `nixos`, in one plain `bash` session (the blocks share `REV` and `TOP`), in the same checkout, with a clean tree. Paste each block whole: each line runs only if the one before succeeded. Never filter or quiet Nix's output; every line it prints is read against the rules. `<target>` is `rpi5` or `rpi5-full`.

1. **Plan.** Record the revision and the fallback setting, then run the dry run and keep its output:

   ```bash
   cd ~/nixos-config && test -z "$(git status --porcelain)" &&
   REV=$(git rev-parse HEAD) && echo "rev: $REV" &&
   test "$(nix config show fallback)" = false && echo "fallback: false" &&
   mkdir -p ~/gate-roots/$REV &&
   nix build --dry-run --no-update-lock-file \
     --option narinfo-cache-positive-ttl 0 \
     --option narinfo-cache-negative-ttl 0 \
     --option allow-import-from-derivation false \
     .#nixosConfigurations.<target>.config.system.build.toplevel 2>&1 | tee ~/gate-roots/$REV/plan.txt
   echo "exit: ${PIPESTATUS[0]}"
   ```

   Every STOP rule in "Reading the result" applies to `plan.txt`. The fallback check is a recorded fact, not the safety argument: if it is not `false`, the block stops and so does the gate.
2. **Fetch only.** Download every "will be fetched" path, and nothing else. `nix-store --realise` on an output path only substitutes it; it never builds. A path the cache no longer holds fails here, before any build starts. Each fetched path gets a GC root under `~/gate-roots/$REV`, so the daily garbage collection cannot remove it before the switch:

   ```bash
   awk '/will be fetched/ {f = 1; next} /will be built|know how to build/ {f = 0} f && $1 ~ "^/nix/store/" {print $1}' \
     ~/gate-roots/$REV/plan.txt > ~/gate-roots/$REV/fetch.txt &&
   wc -l < ~/gate-roots/$REV/fetch.txt &&
   { test ! -s ~/gate-roots/$REV/fetch.txt ||
     nix-store --realise --add-root ~/gate-roots/$REV/fetched --indirect $(cat ~/gate-roots/$REV/fetch.txt); }
   echo "exit: $?"
   ```

   The count must equal the "will be fetched" number in `plan.txt`. The exit code must be 0, with no `error:` line and no `warning:` line other than those in "Known warnings". Otherwise STOP.
3. **Re-plan.** Run the same dry run again, into `replan.txt`. Every STOP rule applies. It must print no "will be fetched" list, and its "will be built" list must be exactly the list in `plan.txt`, which rules 4 and 5 have already passed:

   ```bash
   nix build --dry-run --no-update-lock-file \
     --option narinfo-cache-positive-ttl 0 \
     --option narinfo-cache-negative-ttl 0 \
     --option allow-import-from-derivation false \
     .#nixosConfigurations.<target>.config.system.build.toplevel 2>&1 | tee ~/gate-roots/$REV/replan.txt
   echo "exit: ${PIPESTATUS[0]}"
   diff <(grep -E '^ +/nix/store/.*\.drv$' ~/gate-roots/$REV/plan.txt | sort) \
        <(grep -E '^ +/nix/store/.*\.drv$' ~/gate-roots/$REV/replan.txt | sort) && echo "same build list"
   ```
4. **Build the listed derivations.** Build the toplevel with no remote builders, rooted outside the checkout. It can only build what step 3 listed, because every other path is already on the Pi and rooted:

   ```bash
   nix build --out-link ~/gate-roots/$REV/toplevel --print-out-paths --no-update-lock-file \
     --option narinfo-cache-positive-ttl 0 \
     --option narinfo-cache-negative-ttl 0 \
     --option allow-import-from-derivation false \
     --option builders '' \
     .#nixosConfigurations.<target>.config.system.build.toplevel
   echo "exit: $?"
   ```

   `--option builders ''` keeps the build on the Pi; Nix accepts an empty `builders` from a user who is not trusted. If it prints a warning, that is a STOP like any other. Do not use `--max-jobs 0` here: the toplevel always needs its small local builds (on 12-11, 18 of them), so it would always fail.

   The exit code must be 0, with no `error:` line and no `warning:` line other than those in "Known warnings". Every `building '…'` line must name a derivation from step 3's list. Otherwise STOP.
5. **Confirm.** Run the dry run a third time. Every STOP rule in "Reading the result" applies: exit 0, no `error:` line, no `warning:` line outside "Known warnings", no "don't know how to build" list. It must also print neither a "will be built" nor a "will be fetched" list. Then record the gated toplevel:

   ```bash
   readlink -f ~/gate-roots/$REV/toplevel | tee ~/gate-roots/$REV/toplevel.txt
   ```
6. **Boot artefacts.** Compare the gated system's kernel, kernel modules, initrd, device trees and firmware with the running system's:

   ```bash
   TOP=$(cat ~/gate-roots/$REV/toplevel.txt) &&
   for f in kernel kernel-modules initrd dtbs firmware; do
     a=$(readlink -e /run/current-system/$f); b=$(readlink -e $TOP/$f)
     if [ "$a" = "$b" ]; then echo "same $f"; else echo "DIFFERENT $f: $a -> $b"; fi
   done
   ```

   Any `DIFFERENT` line is a STOP with a question to the owner, even when every path was fetched from a cache.

**The switch that goes with this gate** activates exactly the gated toplevel. It does not evaluate or build anything, and it does not use `nixos-rebuild`, which would evaluate again and build its own helper. From the same checkout:

```bash
cd ~/nixos-config && REV=<the revision recorded in step 1> &&
TOP=$(cat ~/gate-roots/$REV/toplevel.txt) &&
test "$(git rev-parse HEAD)" = "$REV" && test -z "$(git status --porcelain)" &&
test "$(readlink -f ~/gate-roots/$REV/toplevel)" = "$TOP" &&
sudo nix-env -p /nix/var/nix/profiles/system --set "$TOP" &&
sudo "$TOP/bin/switch-to-configuration" switch &&
test "$(readlink -f /run/current-system)" = "$TOP" &&
test "$(git rev-parse HEAD)" = "$REV" &&
echo "switched to $TOP at $REV"
```

Only the final `switched to …` line means success. If it does not print, report the last command that ran and its output at once. Never switch with `sudo nixos-rebuild switch` after a gate run without `sudo`: root evaluates that switch, which is a different evaluation from the one this gate checked.

A gate run is valid only for the revision it ran at. Any change to HEAD, including a merge that changes this runbook, means steps 1-6 run again at the new HEAD before a switch. After a successful switch the system profile holds the toplevel, and `~/gate-roots/$REV` can go: `find ~/gate-roots/$REV -xdev -delete`.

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
