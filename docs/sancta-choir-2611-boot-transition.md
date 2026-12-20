# sancta-choir: 25.11 → 26.11 is a planned boot transition

Done on 2026-12-20: sancta-choir boots 26.11 by default; the 25.11 generation stays in the boot menu as the rollback. This document is kept as the record and for a rollback-and-retry.

The NixOS 26.11 generation changes the D-Bus implementation (classic D-Bus → `dbus-broker`) and moves static routing and DNS setup into separate units. Upstream requires a reboot for the D-Bus change. A live `nixos-rebuild switch` (or `test`) from a 25.11 generation is therefore **never** used for this step:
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

- Save `ip addr`, `ip route`, `ip -6 route`, `/etc/resolv.conf` and `systemctl --failed` to a file.
- Run `"$NEW"/bin/switch-to-configuration dry-activate` and keep the unit list. `sancta-soul-open` and `sancta-soul-mount` must not be in its would-stop, would-restart, would-start or would-reload lists. Listed only under "would NOT stop the following changed units" is expected: every unit embeds store paths, and both carry `X-RestartIfChanged=false` and `X-StopIfChanged=false`.
- Prove that the new cryptsetup opens the soul volume, read-only: with the device and key-file argument taken from the running `sancta-soul-open` script, `luksDump` with the old and the new binary gives identical output, and the new binary's `open --test-passphrase` exits 0.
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
- `/etc/resolv.conf` keeps every saved nameserver, in order, with the same search domain and options. Tailscale on 26.11 adds its IPv6 resolver `fd7a:115c:a1e0::53` after `100.100.100.100`; that line is expected when `resolvconf -l` shows it in the Tailscale record only, `ip -6 route get fd7a:115c:a1e0::53` goes out via `tailscale0`, and both resolvers answer a public and a tailnet name;
- `network-addresses-eth0` and `resolvconf` are active;
- reachability works by IP and by name, tested separately;
- Tailscale is up and Tailscale SSH works;
- `dbus-broker` is active, and `busctl list` and `loginctl` answer;
- `systemctl --failed` is empty;
- `ssh-keyscan -t rsa,ed25519 127.0.0.1 | ssh-keygen -lf -` matches `ssh-keygen -lf` of the host key files (`sshd -T` needs `-C` here because of a `Match LocalPort` block);
- CrowdSec and the SOC alarms run;
- both soul units are active, `findmnt -no SOURCE /var/lib/sancta/.claude` prints `/dev/mapper/sancta-soul`, and `luksDump` matches the copy saved before the reboot. If the mount is missing, run `ls -A /var/lib/sancta/.claude` before aborting and move anything written there aside, so that 25.11 can mount.

**Promote** only then, and only if the booted system is the reviewed build:

```bash
[ "$(readlink -f /run/booted-system)" = "$NEW" ] || { echo "abort: booted system is not NEW"; exit 1; }
nix-env -p /nix/var/nix/profiles/system --switch-generation "$NEWGEN"
/nix/var/nix/profiles/system/bin/switch-to-configuration boot   # entry 0 = 26.11
```

After promotion, `/etc/resolv.conf` with both Tailscale lines is the baseline for later checks.

The reboot ends Sancta's zmx backend. Reopen the Sancta row from the Mac with the `sancta` launcher, which resumes the recorded conversation in a new `sancta-open-*` backend (`docs/agterm-zmx-recovery.md`, "Host reboot or missing zmx daemon"). Recovery is complete when `sessions list` shows that backend running, it holds the only `claude` process, its `--resume` id matches the old record, and Sancta completes a new turn.

**Abort** on a route difference, a DNS difference that removes, reorders or replaces a resolver or that `resolvconf -l` does not attribute to Tailscale, or a new failed unit: reboot into 25.11 from the console, with no live repair. If CrowdSec state is unusable after returning to 25.11, use the restore commands above.

## Residual

With 26.11 promoted, the switch commands in README.md, SECRETS-ROTATION.md and docs/plans/2026-09-20-vigil-handoff.md apply again; their 25.11 notes are removed. A rollback to the 25.11 generation brings the scripts' switch guard back into force.

The scripts' switch guard runs after bash has processed the caller's startup environment (`BASH_ENV`, imported functions). A caller who controls that environment can bypass the guard. It protects against mistakes, not against the operator; this runbook is the control.
