# sancta-choir: 25.11 → 26.11 is a planned boot transition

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
- Run `"$NEW"/bin/switch-to-configuration dry-activate` and keep the unit list. `sancta-soul-open` and `sancta-soul-mount` must not be in it.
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
- the route and DNS captures match the saved ones;
- the 26.11 network route and DNS units are active;
- reachability works by IP and by name, tested separately;
- Tailscale is up and Tailscale SSH works;
- `dbus-broker` is active, and `busctl list` and `loginctl` answer;
- `systemctl --failed` is empty;
- `sshd -T` and `ssh-keyscan` show the expected host keys (rsa and ed25519);
- CrowdSec and the SOC alarms run;
- `mountpoint /var/lib/sancta/.claude` holds.

**Promote** only then, and only if the booted system is the reviewed build:

```bash
[ "$(readlink -f /run/booted-system)" = "$NEW" ] || { echo "abort: booted system is not NEW"; exit 1; }
nix-env -p /nix/var/nix/profiles/system --switch-generation "$NEWGEN"
/nix/var/nix/profiles/system/bin/switch-to-configuration boot   # entry 0 = 26.11
```

**Abort** on any route or DNS difference or a new failed unit: reboot into 25.11 from the console, with no live repair. If CrowdSec state is unusable after returning to 25.11, use the restore commands above.

## Residual

Other documents still show a direct `nixos-rebuild switch` for sancta-choir (README.md, SECRETS-ROTATION.md, docs/plans/2026-09-20-vigil-handoff.md). Each carries a note pointing here; none of them is run on the 25.11 host before the boot transition is accepted.

The scripts' switch guard runs after bash has processed the caller's startup environment (`BASH_ENV`, imported functions). A caller who controls that environment can bypass the guard. It protects against mistakes, not against the operator; this runbook is the control.
