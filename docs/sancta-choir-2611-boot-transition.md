# sancta-choir: 25.11 → 26.11 is a planned boot transition

The NixOS 26.11 generation changes the D-Bus implementation (classic D-Bus → `dbus-broker`) and moves static routing and DNS setup into separate units. Upstream requires a reboot for the D-Bus change. A live `nixos-rebuild switch` (or `test`) from a 25.11 generation is therefore **never** used for this step:
- `scripts/deploy.sh`, `install.sh` and `bootstrap.sh` refuse it;
- `NIXOS_NO_CHECK` is never set.

Requirements:
- someone at the Hetzner console;
- Sancta checkpointed;
- no long-running job on the host.

## Keep 25.11 as the default and boot 26.11 once

GRUB on sancta-choir supports a one-shot entry: `grub.cfg` uses `load_env` and `next_entry`, and `grub-reboot` is installed. NixOS writes entry 0 ("NixOS") as the system profile's current generation, so the profile stays on 25.11 while 26.11 gets its own entry:

```bash
# On sancta-choir, in a clean checkout at the reviewed merge commit:
nixos-rebuild build --flake .#sancta-choir --max-jobs 1 --cores 1
NEW=$(readlink -f result)
CUR=$(readlink /nix/var/nix/profiles/system)          # system-<N>-link, 25.11
nix-env -p /nix/var/nix/profiles/system --set "$NEW"   # adds generation N+1
nix-env -p /nix/var/nix/profiles/system --switch-generation "${CUR//[!0-9]/}"
/nix/var/nix/profiles/system/bin/switch-to-configuration boot   # entry 0 = 25.11
grep -n '^menuentry\|Configuration' /boot/grub/grub.cfg          # find N+1's title
grub-reboot "NixOS - All configurations>Configuration <N+1 title>"
grub-editenv /boot/grub/grubenv list                             # shows next_entry
```

Then reboot. If 26.11 does not come up, the next boot returns to entry 0 (25.11) by itself; from the console, pick entry 0.

## Before the reboot

- Save `ip addr`, `ip route`, `ip -6 route`, `/etc/resolv.conf` and `systemctl --failed` to a file.
- Run `"$NEW"/bin/switch-to-configuration dry-activate` and keep the unit list. `sancta-soul-open` and `sancta-soul-mount` must not be in it.
- Prove a console login.
- Keep a copy of `/var/lib/crowdsec` (`tar` with permissions; record its sha256).

## After booting 26.11

All of these must hold:
- the route and DNS captures match the saved ones;
- the 26.11 network route and DNS units are active;
- reachability works by IP and by name, tested separately;
- Tailscale is up and Tailscale SSH works;
- `dbus-broker` is active, and `busctl list` and `loginctl` answer;
- `systemctl --failed` is empty;
- `sshd -T` and `ssh-keyscan` show the expected host keys (rsa and ed25519);
- CrowdSec and the SOC alarms run;
- `mountpoint /var/lib/sancta/.claude` holds.

**Promote** only then:

```bash
nix-env -p /nix/var/nix/profiles/system --switch-generation <N+1>
/nix/var/nix/profiles/system/bin/switch-to-configuration boot   # entry 0 = 26.11
```

**Abort** on any route or DNS difference or a new failed unit: reboot into 25.11 from the console, with no live repair. If CrowdSec state is unusable after returning to 25.11:
1. stop crowdsec;
2. restore the copy;
3. start it again.
