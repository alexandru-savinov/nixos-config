# sancta-choir: 25.11 → 26.11 is a planned boot transition

Done on 2026-12-20: sancta-choir boots 26.11 by default. The 25.11 generation stays in the boot menu as the rollback only until the store GC removes it (it keeps the newest ten generations); check that the generation and its GRUB entry still exist before relying on it. This document is kept as the record and for a rollback-and-retry.

The NixOS 26.11 generation changes the D-Bus implementation (classic D-Bus → `dbus-broker`) and changes how static addressing, routes and DNS are set up (on sancta-choir: `network-addresses-eth0` applies the addresses and routes, `resolvconf` writes `/etc/resolv.conf`). Upstream requires a reboot for the D-Bus change. A live `nixos-rebuild switch` (or `test`) from a 25.11 generation is therefore **never** used for this step:
- `scripts/deploy.sh`, `install.sh` and `bootstrap.sh` refuse it;
- `NIXOS_NO_CHECK` is never set.

Requirements:
- someone at the Hetzner console;
- Sancta checkpointed;
- no long-running job on the host.

## Keep 25.11 as the default and boot 26.11 once

GRUB on sancta-choir supports a one-shot entry: `grub.cfg` uses `load_env` and `next_entry`, and `grub-reboot` is installed. NixOS writes entry 0 ("NixOS") as the system profile's current generation, so the profile stays on 25.11 while 26.11 gets its own entry. Every command below stops on failure. The block can be re-run: it reuses a generation that already points at 26.11, and an exit at any point puts the system profile back on the running 25.11, so the next menu rewrite still makes 25.11 entry 0.

```bash
set -euo pipefail
# On sancta-choir, in a clean checkout at the reviewed merge commit:
nixos-rebuild build --flake .#sancta-choir --max-jobs 1 --cores 1
NEW=$(readlink -f result)
CUR=$(readlink -f /run/current-system)                 # the running 25.11
CURLINK=$(readlink /nix/var/nix/profiles/system)       # system-<N>-link
CURGEN=${CURLINK//[!0-9]/}
[ "$(readlink -f /nix/var/nix/profiles/system)" = "$CUR" ] || { echo "abort: profile is not the running 25.11"; exit 1; }
# From here on, any exit puts the profile back on the running 25.11.
trap 'nix-env -p /nix/var/nix/profiles/system --switch-generation "$CURGEN"' EXIT
newlinks() {
  for l in /nix/var/nix/profiles/system-*-link; do
    if [ "$(readlink -f "$l")" = "$NEW" ]; then echo "$l"; fi
  done | sort -V
}
# Reuse a generation that already resolves to $NEW (a re-run); otherwise create one.
mapfile -t links < <(newlinks)
if [ "${#links[@]}" -eq 0 ]; then
  nix-env -p /nix/var/nix/profiles/system --set "$NEW"   # prints nothing
  mapfile -t links < <(newlinks)
fi
[ "${#links[@]}" -ge 1 ] || { echo "abort: no generation resolves to NEW"; exit 1; }
NEWGEN=$(basename "${links[-1]}" -link); NEWGEN=${NEWGEN#system-}   # the highest
# Point the profile back at the running 25.11 and rewrite the menu from it.
nix-env -p /nix/var/nix/profiles/system --switch-generation "$CURGEN"
[ "$(readlink -f /nix/var/nix/profiles/system)" = "$CUR" ] || { echo "abort: profile is not 25.11"; exit 1; }
trap - EXIT
/nix/var/nix/profiles/system/bin/switch-to-configuration boot   # entry 0 = 25.11
echo "NEW=$NEW NEWGEN=$NEWGEN"
```

Write `$NEW` and `$NEWGEN` down: the one-shot boot and the promotion need them. Nothing is armed yet, so an unplanned reboot still comes up on 25.11. **Do not reboot yet**: first complete every step under "Before the reboot".

## Before the reboot

- Save `ip addr`, `ip route`, `ip -6 route`, `/etc/resolv.conf` and `systemctl --failed` to a file. From the Mac, also save the admin listener's host key fingerprints by type: `ssh-keyscan -p 2222 -t rsa,ed25519 <choir tailnet name> 2>/dev/null | ssh-keygen -lf - | awk '{print $NF, $2}' | sort`. It must list exactly one `(ED25519)` and one `(RSA)` line.
- Run `"$NEW"/bin/switch-to-configuration dry-activate` and keep the unit list. `sancta-soul-open` and `sancta-soul-mount` must not be in its would-stop, would-restart, would-start or would-reload lists. Listed only under "would NOT stop the following changed units" is expected: every unit embeds store paths, and both carry `X-RestartIfChanged=false` and `X-StopIfChanged=false`.
- Prove that the 26.11 cryptsetup reads the soul volume, without activating it. Take the cryptsetup binary from each generation's `sancta-soul-open` script (`systemctl cat sancta-soul-open` for 25.11, `"$NEW"/etc/systemd/system/sancta-soul-open.service` for 26.11), and the device and key-file argument from the running one. Both `luksDump` runs must exit 0 with identical output; save the 26.11 output to `/root/soul-luksdump-new.txt` for the check after the reboot. The 26.11 binary's `open --test-passphrase` (key verification only; no mapper is created) must exit 0. Never print the key.
- Prove a console login.
- Take a consistent CrowdSec backup into a root-only directory, with CrowdSec stopped. The block stages both files in a fresh directory and publishes it as the backup only after the integrity check prints exactly `ok`; any failed step aborts it, and CrowdSec is started again either way:

  ```bash
  ( set -euo pipefail; umask 077
  B=/root/crowdsec-pre-2611
  [ ! -e "$B" ] || { echo "abort: $B exists; move it aside first"; exit 1; }
  T=$(mktemp -d /root/crowdsec-pre-2611.XXXXXX)   # fresh staging directory, mode 0700
  trap 'systemctl start crowdsec.service' EXIT
  systemctl stop crowdsec.service
  sqlite3 /var/lib/crowdsec/state/crowdsec.db ".backup '$T/crowdsec.db'"
  install -m 0600 /var/lib/crowdsec/state/local_api_credentials.yaml "$T/"
  systemctl start crowdsec.service; trap - EXIT
  [ "$(sqlite3 "$T/crowdsec.db" 'PRAGMA integrity_check;')" = ok ] || { echo "abort: integrity check failed; staging left in $T"; exit 1; }
  ( cd "$T" && sha256sum crowdsec.db local_api_credentials.yaml > SHA256SUMS )
  mv -T "$T" "$B" )   # the backup exists only once it is complete and verified
  ```

  Restore (only on the 25.11 generation, if CrowdSec state is unusable after an abort). Both files are verified and staged next to the live ones before CrowdSec is stopped; the swap is then two renames on the same filesystem. The replaced files are kept as `*.pre-restore` (a second run refuses while they exist), and CrowdSec is started again on every path. If the swap stops part-way, the staged files are still there as `*.restore` and the old ones as `*.pre-restore`: put the pair back by hand from those before starting again.

  ```bash
  ( set -euo pipefail   # stops at the first failure
  S=/var/lib/crowdsec/state
  cd /root/crowdsec-pre-2611
  sha256sum -c SHA256SUMS
  [ "$(sqlite3 crowdsec.db 'PRAGMA integrity_check;')" = ok ]
  for f in crowdsec.db crowdsec.db-wal crowdsec.db-shm local_api_credentials.yaml; do
    [ ! -e "$S/$f.pre-restore" ] || { echo "abort: $S/$f.pre-restore exists (an earlier restore)"; exit 1; }
  done
  install -m 0600 -o crowdsec -g crowdsec crowdsec.db "$S/crowdsec.db.restore"
  install -m 0600 -o crowdsec -g crowdsec local_api_credentials.yaml "$S/local_api_credentials.yaml.restore"
  cmp crowdsec.db "$S/crowdsec.db.restore"
  cmp local_api_credentials.yaml "$S/local_api_credentials.yaml.restore"
  trap 'systemctl start crowdsec.service' EXIT
  systemctl stop crowdsec.service
  for f in crowdsec.db crowdsec.db-wal crowdsec.db-shm local_api_credentials.yaml; do
    [ ! -e "$S/$f" ] || mv "$S/$f" "$S/$f.pre-restore"
  done
  mv "$S/crowdsec.db.restore" "$S/crowdsec.db"
  mv "$S/local_api_credentials.yaml.restore" "$S/local_api_credentials.yaml" )
  ```

## Boot 26.11 once

Only after every step above holds. This arms the one-shot entry and reboots; it refuses without a verified CrowdSec backup or with the profile off the running 25.11:

```bash
set -euo pipefail
NEWGEN=<the number written down above>
[ "$(readlink -f /nix/var/nix/profiles/system)" = "$(readlink -f /run/current-system)" ] || { echo "abort: profile is not the running 25.11"; exit 1; }
( cd /root/crowdsec-pre-2611 && sha256sum -c SHA256SUMS ) || { echo "abort: no verified CrowdSec backup"; exit 1; }
# Take the 26.11 entry's title verbatim from grub.cfg (exactly one match).
mapfile -t titles < <(sed -n "s/^ *menuentry \"\(NixOS - Configuration $NEWGEN (.*)\)\" .*/\1/p" /boot/grub/grub.cfg)
[ "${#titles[@]}" -eq 1 ] || { echo "abort: ${#titles[@]} menu entries for generation $NEWGEN"; exit 1; }
grub-reboot "NixOS - All configurations>${titles[0]}"
systemctl reboot
```

If 26.11 does not come up, the next boot returns to entry 0 (25.11) by itself; from the console, pick entry 0.

## After booting 26.11

All of these must hold:
- the route captures match the saved ones;
- `/etc/resolv.conf` equals the saved copy. The only accepted difference is exactly one added line, `nameserver fd7a:115c:a1e0::53`, directly after `nameserver 100.100.100.100` (Tailscale 1.104 on 26.11 publishes its IPv6 resolver). That line is accepted only when `resolvconf -l` shows it in the Tailscale record and in no other, `ip -6 route get fd7a:115c:a1e0::53` goes out via `tailscale0`, and on choir `host -W 3 -t A github.com <server>` and `host -W 3 -t A <choir tailnet name> <server>` both answer for each of `100.100.100.100` and `fd7a:115c:a1e0::53` (`host` is in choir's system path on 26.11; check `command -v host` before the reboot);
- `network-addresses-eth0` and `resolvconf` are active;
- reachability works by IP and by name, tested separately;
- Tailscale is up and Tailscale SSH works;
- `dbus-broker` is active, and `busctl list` and `loginctl` answer;
- `systemctl --failed` is empty;
- from the Mac, the same by-type fingerprint command lists exactly one `(ED25519)` and one `(RSA)` line, equal to the saved ones, and a normal admin login on port 2222 works (`sshd -T` needs `-C` here because of a `Match LocalPort` block);
- CrowdSec and the SOC alarms run;
- both soul units are active, `findmnt -no SOURCE /var/lib/sancta/.claude` prints `/dev/mapper/sancta-soul`, and `luksDump` with the running cryptsetup equals `/root/soul-luksdump-new.txt`. If the mount is missing, run `ls -A /var/lib/sancta/.claude` before aborting and move anything written there aside, so that 25.11 can mount.

**Promote** only then, and only if the booted system is the reviewed build:

```bash
set -euo pipefail
NEW=<the path written down above>
NEWGEN=<the number written down above>
[ "$(readlink -f /run/booted-system)" = "$NEW" ] || { echo "abort: booted system is not NEW"; exit 1; }
[ "$(readlink -f /nix/var/nix/profiles/system-"$NEWGEN"-link)" = "$NEW" ] || { echo "abort: generation $NEWGEN is not NEW"; exit 1; }
nix-env -p /nix/var/nix/profiles/system --switch-generation "$NEWGEN"
[ "$(readlink -f /nix/var/nix/profiles/system)" = "$NEW" ] || { echo "abort: profile is not NEW"; exit 1; }
/nix/var/nix/profiles/system/bin/switch-to-configuration boot   # entry 0 = 26.11
```

After promotion, `/etc/resolv.conf` with both Tailscale lines is the baseline for later checks.

**Rollback after promotion.** Picking 25.11 once from the GRUB menu leaves the profile and entry 0 on 26.11, so the next unattended reboot returns to 26.11. To make 25.11 the default again, from the console on that 25.11 boot: check that `readlink -f /run/booted-system` is the 25.11 generation's path, run `nix-env -p /nix/var/nix/profiles/system --switch-generation <the 25.11 number>`, check that the profile resolves to the booted path, then run `/nix/var/nix/profiles/system/bin/switch-to-configuration boot`. A retry of this runbook starts only after that, since its first block requires the profile to equal the running 25.11.

The reboot ends Sancta's zmx backend. Reopen the Sancta row from the Mac with the `sancta` launcher, which resumes the recorded conversation in a new `sancta-open-*` backend (`docs/agterm-zmx-recovery.md`, "Host reboot or missing zmx daemon"). Recovery is complete when `sudo -iu sancta sessions list` shows that backend running, its `claude --resume` id matches the old record, exactly one `claude` process runs with that id (its own `bash` and `zmx` wrappers also carry it; other Claude processes, such as the headless worker, may run), and Sancta completes a new turn.

**Abort** on a route difference, any `/etc/resolv.conf` difference other than the one accepted Tailscale line above, or a new failed unit: reboot into 25.11 from the console, with no live repair. If CrowdSec state is unusable after returning to 25.11, use the restore commands above.

## Residual

With 26.11 promoted, the switch commands in README.md, SECRETS-ROTATION.md and docs/plans/2026-09-20-vigil-handoff.md apply again. Each keeps a note that they must not run on a 25.11 generation after a rollback: the scripts refuse that switch, but a plain `nixos-rebuild switch` does not.

The scripts' switch guard runs after bash has processed the caller's startup environment (`BASH_ENV`, imported functions). A caller who controls that environment can bypass the guard. It protects against mistakes, not against the operator; this runbook is the control.
