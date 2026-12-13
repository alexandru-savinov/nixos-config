# rpi5: check the cache before a switch

Run this on the Pi **before any command that can build a Pi system** (`<target>` is `rpi5` or `rpi5-full`): `nixos-rebuild build`, `nixos-rebuild switch`, `nixos-rebuild boot` or `nix build` of the toplevel. Do it every time the change touches the kernel, the firmware, `flake.lock` or the NixOS release. This dry run is the gate for that switch. Any CI check is informational only.

Whoever deploys, whether an agent or the owner, runs it on the Pi and reads the result before running anything else.

Every Pi build or switch line anywhere in this repo is subject to this gate; none is a standalone instruction. The bootstrap, install and deploy scripts refuse Pi targets. A Pi is switched only by `scripts/rpi5-gate.sh` from this checkout, or by the owner's override below.

**Hard gate 2, as ruled (Mythos, 2026-12-11):**

> Hard gate 2 forbids the bootstrap, install and deploy scripts, and any tool that selects a source other than the local checkout at the recorded HEAD. It does not forbid `scripts/rpi5-gate.sh`, which evaluates only `git+file://<checkout>?rev=<HEAD>`, refuses a dirty tree and takes no ref argument.

A Pi switch is `scripts/rpi5-gate.sh switch`, run by the owner; see "The gate and switch" below. The owner override there is a fallback for when the script cannot run.

**NixOS 26.11 upgrade:** do not switch `rpi5-full` to 26.11 until at least 48 hours after `sancta-choir` has actually switched to it.

## Why

The Pi cannot compile its own kernel and firmware within its memory and time budget. If the binary cache no longer holds the pinned kernel or firmware, a switch starts a multi-hour source build on the Pi. This happened in December 2026: the vendor cache evicted the 6.12.47 kernel and firmware. A `nixos-rebuild build` starts the same compile, so the check must come before it too.

A dry run on the Pi itself shows the real plan, for this store and these caches, before anything is built.

## Step

From the checkout you are about to deploy, on the Pi, with `<target>` set to the configuration you will switch (`rpi5` or `rpi5-full`):

```bash
nix build --dry-run --no-update-lock-file \
  --option narinfo-cache-positive-ttl 0 \
  --option narinfo-cache-negative-ttl 0 \
  --option allow-import-from-derivation false \
  .#nixosConfigurations.<target>.config.system.build.toplevel
echo "exit: $?"
```

**Same checkout, same revision, same target.** Gate and switch run in the same local checkout, with a clean tree (`git status --porcelain` empty), the same `git rev-parse HEAD` and the same `<target>`. Never switch a Pi from a `github:` ref. Record `git rev-parse HEAD` before the gate and check it again just before the switch.

What each part does:
- **No `sudo`:** on the Pi, `sudo nix build` fails on the checkout, which `nixos` owns (libgit2 ownership), so the dry run runs as `nixos`. The Nix daemon then ignores the two TTL options and says so; see "Dry run without `sudo`" below.
- **The two TTL options** would make Nix ask the caches again instead of reusing remembered answers, so that a recent eviction shows up. They take effect only for a trusted user. On the Pi, as `nixos`, the daemon ignores them and prints the two warnings below: those warnings show the overrides were ignored, so cached answers stay eligible for reuse.
- **`allow-import-from-derivation false`** stops evaluation from building anything.
- **`--no-update-lock-file`** stops Nix from changing the `flake.lock` you reviewed. If Nix reports that it needs to update the lock file, stop: the checkout is not the one you reviewed.

## Reading the result

Nix prints up to three lists:
- `these N paths will be fetched`: downloads from a cache. These are fine.
- `these N derivations will be built`: local builds. Check every entry against the rules below.
- `don't know how to build these paths`: always a STOP.

**Stop and do not switch** if any of these happens:
1. The exit code is not 0, or Nix prints any `error:` line.
2. Nix prints any `warning:` line that is not exactly identical to a line in the known-warnings list below, for example an unreachable substituter. The two "not a trusted user" TTL lines are known only under the condition in "Dry run without `sudo`" below.
3. A "don't know how to build these paths" list appears.
4. The "will be built" list has **any kernel, firmware or device-tree derivation**. The names below are examples only, not a complete list:
   - kernel: `linux_rpi`, `linux-rpi`, `linux-config-`, `linux-6.`;
   - firmware: `raspberrypi-firmware`, `raspberrypi-wireless-firmware`, `firmware-nonfree`, `linux-firmware`, `bluez-firmware`, `sof-firmware`, `alsa-firmware`, `zd1211-firmware`, `intel2200BGFirmware`, and the aggregate `firmware` derivation;
   - device tree: `dtbs`, `device-tree-overlays`.

   The packaging steps in "Packaging of fetched kernel and firmware" below are the only exception, and only under the condition stated there. The kernel derivation itself (for example `linux_rpi-bcm2712-6.12.47-stable_20250916`, with no `-modules` suffix) and every vendor firmware package are never an exception.
5. The "will be built" list has **any entry not on the expected list below**, including any entry you cannot classify.
6. The two "not a trusted user" TTL lines were printed: the gate is not cleared. An agent stops; only the owner proceeds, with `scripts/rpi5-gate.sh switch` (or its fallback override).

### Known warnings

**Status: captured on the Pi.** The first gate run on the Pi was on 2026-12-11, at `23e954d`, as the `nixos` user. It printed the evaluation warning below and the two "not a trusted user" lines in the next subsection, and no other `warning:` line.

A warning line may be ignored only if it is **exactly identical** to this line. Nothing in it is a pattern or a placeholder:

```text
evaluation warning: 'system' has been renamed to/replaced by 'stdenv.hostPlatform.system'
```

Every other `warning:` line is a STOP, including any substituter warning and this message with any character changed. The two lines in the next subsection are the only exception, and only under the condition stated there. A line not listed here is added only through a reviewed PR.

#### Dry run without `sudo`: the TTL options are ignored

The dry run runs as `nixos`, which is not in `trusted-users` (only `root` is). The Nix daemon then ignores the two TTL options and prints these two lines, each possibly several times. They are known only when the dry run runs without `sudo`, and only if each line is **exactly identical** to one of these:

```text
warning: ignoring the client-specified setting 'narinfo-cache-negative-ttl', because it is a restricted setting and you are not a trusted user
warning: ignoring the client-specified setting 'narinfo-cache-positive-ttl', because it is a restricted setting and you are not a trusted user
```

With `sudo`, these two lines must not appear; if they appear on a `sudo` run, it is a STOP.

**A dry run that prints them does not clear the gate on its own.** They show the TTL overrides were ignored, so the daemon's remembered cache answers stay eligible for reuse: a "present" answer is kept for up to 30 days (`narinfo-cache-positive-ttl` 2592000 on the Pi). A path evicted from the cache since then can still show as "will be fetched". `fallback false` does not stop Nix from then building that path from source. So:
- **An agent** that sees these two lines stops. It may gather evidence for the owner only by dry runs and reads: it never builds or pre-builds anything, because a build can turn a stale cache entry into a local build, the kernel included. It does not switch the Pi.
- **The owner** switches with `scripts/rpi5-gate.sh switch`, which fetches first, roots and builds only the plan (below).

#### The gate and switch: `scripts/rpi5-gate.sh`

Only the owner runs `switch`. An agent may run `plan` only, which evaluates and dry-runs and builds nothing. Run it as `nixos` from the checkout, directly, not through another shell:

```bash
cd ~/nixos-config
scripts/rpi5-gate.sh plan rpi5-full
# Read the printed plan against rules 1 to 5. If it passes, the owner runs the line it prints:
scripts/rpi5-gate.sh switch rpi5-full <token>
```

- **What `plan` prints.** The dry run, in full, and a token: the sha256 of the revision, the target and the sorted "will be built" list. Every line of that list must be a plain `.drv` line, and their number must equal the "will be built" header, or it stops.
- **What `switch` does, in one process under one lock:**
  1. It plans again and refuses a different token.
  2. It fetches only the plan's "will be fetched" paths. `nix-store --realise` on a plain output path only substitutes it, so a path the cache no longer holds fails here, before anything is built.
  3. It holds a GC root on every present path of the toplevel's derivation closure.
  4. It re-plans: nothing may be left to fetch, and the build list must be unchanged.
  5. It builds only those derivations, with no remote builders.
  6. It confirms an empty plan.
  7. It compares the boot surface (below).
  8. It prints the recovery line, activates exactly the gated toplevel (`nix-env --set`, then its `switch-to-configuration switch` in the transient unit `rpi5-gate-switch-to-configuration`, started with `systemd-run` as `nixos-rebuild` does, so a dropped session does not stop it half-way), and checks the result.
- **How to read the result.** Every failure exits non-zero, and every failure before activation happens before any `sudo`. Only the last line, `switched to …`, means success.
- **What it evaluates.** It evaluates only `git+file://<checkout>?ref=HEAD&rev=<HEAD>` of a clean checkout. The `ref=HEAD` avoids a "could not read HEAD ref" warning that the detached checkout otherwise prints. It takes no ref argument.
- **Its environment.** It starts again under `env -i` with a fixed `PATH` and `HOME`. The interpreter is `bash -p`, so no `BASH_ENV` and no exported functions reach it.
- **Its test.** `tests/rpi5-gate-test.sh` (the `rpi5-gate` flake check) injects a failure at every guard and checks that the activation is never reached. Its `nix` stub accepts only the exact arguments the script passes (the pinned `rev=` installable and every option), and a successful switch must call `sudo` with exactly the two expected argument vectors.

**Boot surface.**

> The switch changes nothing on the firmware partition except adding the new generation, when all three hold:
> 1. the gated system's loader installer, bootspec, kernel, initrd, device trees and kernel parameters equal the running system's;
> 2. the live `config.txt`, with its `os_prefix=` line removed, equals the `config.txt` the running system's loader generates, with the same line removed;
> 3. the live `os_prefix` directory's `system-link` names the running system, which is also the booted one.
>
> If any of these fails, the script prints the diff and a hash of it, and stops. Only the owner may continue, by running `switch <target> <token> --accept-boot-change <hash>`.
>
> After activation, the script reads `os_prefix` again from the new `config.txt`. Its `system-link` must name the gated system. Unless a boot change was accepted, the rest of `config.txt` must be unchanged.

**Condition 2 is checked more strictly than written: the whole file, with the `os_prefix=` line included.** On this loader:
- the generated `config.txt` is the store file `boot.loader.raspberry-pi.configTxtPackage`, which `install-firmware.sh` copies to `/boot/firmware/config.txt` verbatim on every switch;
- `os_prefix=nixos/default/` is the same for every generation.

Removing that line would add nothing, and the whole-file compare also catches an edited `os_prefix`. The script finds the running system's generated file from its `switch-to-configuration` (the INSTALL_BOOTLOADER script, then `install-firmware.sh`, then `config.txt`, one match at each step). After activation it checks the whole file unchanged. The boot diff also shows the running and the gated systems' generated `config.txt` against each other, so a new loader installer shows what it will write; under an accepted boot change, the live `config.txt` after activation must equal the gated system's generated one. The loader installer is compared as the whole `export INSTALL_BOOTLOADER='…'` line of the wrapper, never as a substring, and an `os_prefix` that is empty, absolute or contains `..` stops the run.

Verified on the Pi on 2026-12-13 (read-only): /run/current-system/bin/switch-to-configuration has exactly one `export INSTALL_BOOTLOADER='…'` line in this format.

**If activation fails.** Before it activates, the script prints the one recovery line with `N` filled in. If the activation unit fails, the script stops; read `/run/current-system` (and `journalctl -u rpi5-gate-switch-to-configuration`) first. Only the owner runs it:

```bash
sudo nix-env -p /nix/var/nix/profiles/system --switch-generation N && sudo /nix/var/nix/profiles/system-N-link/bin/switch-to-configuration boot
```

If generation `N` is gone, the first command fails and nothing is written. Recovery is run by the owner only, by hand, and takes no lock. Another session moving the system profile during recovery is not covered; the next-boot read-back after recovery is the check.

**What it does not cover.** Not covered: a session that runs `nixos-rebuild`, `nix-env` on the system profile or a garbage collection by hand while the script runs; anyone who already has `nixos` or root; the cache signing keys. The script's lock excludes only other runs of the script.

**Fallback: owner override (only when `scripts/rpi5-gate.sh` cannot run).** Only the owner runs this, once per switch, in the same fetch-first order as the script:
1. Clean tree; record `git rev-parse HEAD`.
2. Dry run as `nixos`; read the plan against rules 1 to 5.
3. Fetch exactly the step-2 "will be fetched" paths, and nothing else: `nix-store --realise <path> …`. On a plain output path this only substitutes; a path no longer in the cache fails here, before any build. Then dry run again: nothing to fetch, and the same "will be built" list as step 2. Only then build the toplevel as `nixos` and record its store path.
4. Dry run again: nothing to build or fetch.
5. Save a copy of `/boot/firmware/config.txt`.
6. `nixos-rebuild switch --flake .#<target> --sudo`.
7. `/run/current-system` equals the path from step 3; `HEAD` is unchanged; diff `config.txt` against the copy.

Known residual of the fallback: `nixos-rebuild` evaluates again and may build its own helper (Codex r1, finding 2). The owner accepts this per switch. Without GC roots, a garbage collection between step 3 and the build can still drop a present input; the owner watches the build output and interrupts it if a `building` line names a derivation not in the step-2 plan.

Gate 3 is unchanged: the 48-hour rule for 26.11 stands, and an aggregate-only `firmware` build is an owner question.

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
