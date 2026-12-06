# rpi5: check the cache before a switch

Run this on the Pi before every `nixos-rebuild switch` that changes the kernel, the firmware or `flake.lock`. It is the gate for that switch. Any CI advisory check is informational only.

## Why

The Pi cannot compile its own kernel and firmware within its memory and time budget. If the binary cache no longer holds the pinned kernel or firmware, a switch starts a multi-hour source build on the Pi. This happened in December 2026: the vendor cache evicted the 6.12.47 kernel and firmware. A dry run on the Pi itself shows the real plan, for this store and these caches, before anything is built.

## Step

From the checkout you are about to deploy, on the Pi:

```bash
sudo nix build --dry-run --no-update-lock-file \
  --option narinfo-cache-positive-ttl 0 \
  --option narinfo-cache-negative-ttl 0 \
  .#nixosConfigurations.rpi5-full.config.system.build.toplevel
```

- `sudo` matches the switch, which also evaluates as root, and makes the Nix daemon honour the two options.
- The two TTL options make Nix ask the caches again instead of reusing remembered answers, so a recent eviction shows up.
- `--no-update-lock-file` stops Nix from changing the `flake.lock` you reviewed. If Nix reports that it needs to update the lock file, stop: the checkout is not the one you reviewed.

## Reading the result

Nix prints up to two lists:
- `these N paths will be fetched`: downloads from a cache. These are fine.
- `these N derivations will be built`: local builds.

**Stop and do not switch** if the "will be built" list contains any of:
- `linux_rpi`, `linux-rpi` or `linux-config-` (the kernel);
- `raspberrypi-firmware`, `raspberrypi-wireless-firmware`, `firmware-nonfree`, `linux-firmware` or `bluez-firmware`;
- `dtbs` or `device-tree-overlays`.

Also stop if any of these happens:
- the command exits with an error;
- it warns that a substituter is unreachable or that a setting was ignored;
- the "will be built" list is unexpectedly long, which usually means a cache could not be reached.

Small local builds, such as `etc`, unit files, `initrd-…` or `*-modules-shrunk`, are expected and fine.

If the check stops the switch, the fix is a pin move to a vendor revision whose kernel and firmware are cached (see the vendor cache issue). Do not build on the Pi.
