# Soul-mirror VAULT (puller half) — the rpi5 end of the choir↔rpi5 soul-mirror.
#
# REWORKED 2026-07-22 (push→pull, tailnet ACL correction): the tailnet ACL is
# choir=source-only / rpi5=home-reaches-out — "home/rpi5 reaches OUT to
# cloud/choir, cloud never reaches IN". A choir→rpi5 push (the OLD design)
# violated that invariant (it needed choir→rpi5, which the ACL forbids). This
# rework flips it: rpi5 now PULLS the already-encrypted archives FROM choir
# over the tailnet to choir's OpenSSH listener on port 2222. Choir makes ZERO
# outbound connections — see modules/services/sancta-soul-mirror.nix, whose
# only network-facing surface now is a READ-ONLY rrsync endpoint that THIS
# host connects TO, never the reverse.
#
# This host rsyncs choir's local vault (cfg.remoteDir on choir, i.e. the
# producer's `localDir`) into ITS OWN vault (cfg.vaultDir) via a DEDICATED
# pull ssh key (agenix: secrets/soul-mirror-pull-ssh-key.age, private half
# decrypted only on rpi5). The matching PUBLIC key is authorized on choir
# behind a restricted READ-ONLY rrsync forced command (see pullPubKey in
# sancta-soul-mirror.nix) — that key can read ciphertext out of one directory
# and nothing else: no write, no shell, no other path.
#
# Archives are persisted DIRECTLY as the .age files pulled from choir — NO
# restic, NO re-encryption. The payload is already age-ciphertext; wrapping it
# in another encrypted-backup layer would be pure overhead and would also
# complicate restore (a restore must be able to `age -d` the file straight out
# of this vault, unwrapped). This vault dir is a separate namespace from
# /root/dr (the rpi5→sancta-claw self-backup vault) so the two never collide.
#
# ZERO-KNOWLEDGE (shape 2, UNCHANGED by this rework): this host holds ONLY
# ciphertext and NO recovery key. A root compromise of the home-facing rpi5
# still cannot open the soul. Restore is done off-host with the recovery key
# (Bitwarden / a keyed host) — never here.
#
# PROVISIONING (his-hand, one-time):
#   a. Generate the pull key ON (or for) rpi5:
#        ssh-keygen -t ed25519 -C "rpi5 -> sancta-choir soul-mirror pull" -f /tmp/smp
#   b. Put the PRIVATE half into agenix (only rpi5 decrypts it):
#        agenix -e secrets/soul-mirror-pull-ssh-key.age   # paste /tmp/smp (private)
#   c. Put the PUBLIC half (/tmp/smp.pub) into
#      services.sancta-soul-mirror.pullPubKey on sancta-choir.
#   d. Rebuild choir to authorize the key on 2222, then rebuild rpi5-full. (only after the Pi cache gate: `docs/rpi5-switch-cache-check.md`)
#   e. The recovery age key is UNCHANGED and stays off-rpi5 — this rework only
#      changes which host dials out, not restore capability.
#
# RETIRED: the OLD choir→rpi5 PUSH key (agenix sancta-soul-mirror-push-ssh-key,
# authorized here as `backupPushPubKey` under root with a put/sha256/list/
# prune forced command) is gone. This host no longer authorizes ANY inbound
# key from choir — choir cannot reach in, full stop.

{ config, lib, pkgs, ... }:

let
  inherit (lib) mkEnableOption mkOption mkIf types escapeShellArg;
  cfg = config.services.soul-mirror-pull;

  inherit (pkgs) coreutils openssh rsync;
  cu = "${coreutils}/bin";

  etcKnownHosts = "/etc/soul-mirror-pull/known_hosts";
  effectiveKnownHosts =
    if cfg.knownHostsEntry != "" then etcKnownHosts else cfg.knownHostsFile;

  pullScript = pkgs.writeShellScript "soul-mirror-pull" ''
    set -euo pipefail
    umask 077

    VAULT=${escapeShellArg cfg.vaultDir}
    REMOTE_HOST=${escapeShellArg cfg.remoteHost}
    REMOTE=${escapeShellArg cfg.remoteUser}@$REMOTE_HOST
    REMOTE_DIR=${escapeShellArg cfg.remoteDir}
    KEEP=${toString cfg.keep}
    SSH_KEY=${escapeShellArg cfg.sshKeyFile}

    ${cu}/mkdir -p "$VAULT"; ${cu}/chmod 700 "$VAULT"

    # ── no-auth self-suppression (safe to merge+rebuild before the key exists).
    if [ ! -s "$SSH_KEY" ]; then
      echo "no pull ssh key ($SSH_KEY) — self-suppressing (no-auth)" >&2; exit 0
    fi
    if ! ${openssh}/bin/ssh-keygen -y -f "$SSH_KEY" >/dev/null 2>&1; then
      echo "pull ssh key is a placeholder / unusable — self-suppressing (no-auth)" >&2; exit 0
    fi

    # The persistent timer can fire at boot before tailscaled can reach choir.
    # Accept a relayed reply and avoid opening a connection to sshd. The outer
    # timeout bounds a tailscaled that accepts the request and then stalls.
    for ((attempt = 1; ; attempt++)); do
      if ${cu}/timeout -k 1s 8s ${config.services.tailscale.package}/bin/tailscale ping --c 1 --timeout 5s --until-direct=false "$REMOTE_HOST" >/dev/null 2>&1; then
        break
      fi
      if (( attempt == 30 )); then
        echo "soul-mirror-pull: tailnet endpoint $REMOTE_HOST is unreachable after $attempt attempts" >&2
        exit 1
      fi
      ${cu}/sleep 2
    done

    SSH="${openssh}/bin/ssh -p ${toString cfg.remotePort} -i $SSH_KEY -F /dev/null -o GlobalKnownHostsFile=/dev/null -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=${
      if effectiveKnownHosts != null then "yes -o UserKnownHostsFile=${effectiveKnownHosts}" else "accept-new"
    } -o ConnectTimeout=30"

    # ── rsync PULL: rpi5 initiates → choir's read-only rrsync endpoint
    # (confined to REMOTE_DIR) → this vault. Only ciphertext crosses the wire;
    # persisted DIRECTLY, no re-encryption. choir's endpoint rejects writes and
    # any path outside REMOTE_DIR, so this can only ever read what choir
    # deliberately published there.
    # Omit the producer's staging files before the sender lists them, since
    # choir can remove or rename them while a pull is in progress.
    echo "=== rsync pull ← $REMOTE:$REMOTE_DIR ==="
    ${rsync}/bin/rsync -az \
      --exclude='/sancta-soul-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].tar.gz.age.tmp' \
      -e "$SSH" \
      "$REMOTE:$REMOTE_DIR" "$VAULT/"

    # ── prune: keep newest $KEEP in THIS vault. Independent of choir's own
    # local retention — rpi5 owns its own count on its own schedule.
    echo "=== prune vault (keep last $KEEP) ==="
    OLD_LIST=$(${cu}/ls -1 "$VAULT"/sancta-soul-*.tar.gz.age 2>/dev/null \
      | ${cu}/sort | ${cu}/head -n -"$KEEP" || true)
    if [ -n "$OLD_LIST" ]; then
      while IFS= read -r old; do [ -n "$old" ] || continue
        echo "pruning vault: $old"; ${cu}/rm -f "$old"; done <<< "$OLD_LIST"
    fi

    echo "=== soul-mirror-pull OK: vault=$VAULT (age-ciphertext only, zero-knowledge) ==="
  '';

  # ── staleness dead-man's-switch (receiver-owned, UNCHANGED by the rework):
  # a dead/off choir, a missing timer, or a broken tailnet all look the same
  # from here — no fresh archive lands. So THIS host (always-on) flags loud if
  # the newest archive in the vault is older than the threshold, regardless of
  # whether it's the puller failing or choir never having produced one.
  stalenessThresholdDays = 8;
  stampFile = "${cfg.vaultDir}/.soul-mirror-staleness-alert";
  # Retired openclaw path — the script reads it OPTIONALLY (jq … || true), so
  # the telegram leg self-suppresses when it is absent and the alert degrades
  # to journal+stamp. Do NOT list it in ReadOnlyPaths: a no-dash entry on an
  # absent path stays harmless only because ProtectSystem=strict already
  # mounts / read-only and systemd drops the redundant entry as a no-op
  # (probed on rpi5 2026-08-22: path absent, 3 consecutive clean runs).
  ocConfig = "/var/lib/openclaw/.openclaw/openclaw.json";

  stalenessScript = pkgs.writeShellScript "soul-mirror-staleness-check" ''
    set -uo pipefail
    DIR=${cfg.vaultDir}; THRESHOLD_DAYS=${toString stalenessThresholdDays}
    STAMP=${stampFile}; OC_CONFIG=${ocConfig}
    NEWEST=$(${cu}/ls -1t "$DIR"/sancta-soul-*.tar.gz.age 2>/dev/null \
      | ${cu}/head -n 1 || true)
    fail_loud() {
      msg="$1"
      echo "$msg" | ${pkgs.systemd}/bin/systemd-cat -t soul-mirror-staleness -p err
      ${cu}/printf '%s %s\n' "$(${cu}/date -Iseconds)" "$msg" > "$STAMP" || true
      TOKEN=$(${pkgs.jq}/bin/jq -r '.channels.telegram.botToken // empty' "$OC_CONFIG" 2>/dev/null || true)
      CHAT_ID=$(${pkgs.jq}/bin/jq -r '.channels.telegram.chatId // empty' "$OC_CONFIG" 2>/dev/null || true)
      if [ -n "$TOKEN" ] && [ -n "$CHAT_ID" ]; then
        ${pkgs.curl}/bin/curl -sf -X POST "https://api.telegram.org/bot$TOKEN/sendMessage" \
          -d "chat_id=$CHAT_ID" -d "text=🔴 [rpi5] $msg" --max-time 10 || true
      fi
      exit 1
    }
    # Vigil watches this marker's age. It carries the newest archive's mtime,
    # or one second past the epoch when the vault has none (Vigil treats 0 as
    # unreadable), so a wiped vault reads as stale.
    MARKER="$STATE_DIRECTORY/newest-archive"
    # Both units publish under one lock, and the seed writes only while the
    # marker is still absent, so it can never replace a newer check result.
    publish_marker() {
      exec 8< "$STATE_DIRECTORY" && ${pkgs.util-linux}/bin/flock 8 || exit 1
      if [ "''${MARKER_ONLY:-0}" = 1 ] && [ -e "$MARKER" ]; then
        exec 8<&-
        return 0
      fi
      TMP_MARKER=$(${cu}/mktemp -- "$MARKER.XXXXXX") || exit 1
      trap '${cu}/rm -f -- "$TMP_MARKER"' EXIT
      ${cu}/chmod 0644 "$TMP_MARKER" \
        && ${cu}/touch "$@" "$TMP_MARKER" \
        && ${cu}/mv -fT -- "$TMP_MARKER" "$MARKER" || exit 1
      trap - EXIT
      exec 8<&-
    }
    # The seed unit only publishes the first marker; alerts stay with the check.
    if [ -z "$NEWEST" ]; then
      publish_marker -d @1
      [ "''${MARKER_ONLY:-0}" = 1 ] && exit 0
      fail_loud "soul-mirror STALE: NO archive in $DIR — never landed or wiped"; fi
    publish_marker -r "$NEWEST"
    [ "''${MARKER_ONLY:-0}" = 1 ] && exit 0

    NOW=$(${cu}/date +%s); MTIME=$(${cu}/stat -c %Y "$NEWEST")
    AGE_DAYS=$(( (NOW - MTIME) / 86400 ))
    echo "newest: $(${cu}/basename "$NEWEST") — age ''${AGE_DAYS}d (threshold ''${THRESHOLD_DAYS}d)"
    if [ "$AGE_DAYS" -gt "$THRESHOLD_DAYS" ]; then
      fail_loud "soul-mirror STALE: newest is ''${AGE_DAYS}d old (> ''${THRESHOLD_DAYS}d) — choir producer or the pull may be dead/off"; fi
    ${cu}/rm -f "$STAMP" 2>/dev/null || true
    echo "soul-mirror fresh (''${AGE_DAYS}d ≤ ''${THRESHOLD_DAYS}d) — dead-man's-switch OK"
  '';
in
{
  options.services.soul-mirror-pull = {
    enable = mkEnableOption "Sancta soul-mirror puller (rpi5 pulls the choir vault via rsync over a restricted read-only endpoint)";

    sshKeyFile = mkOption {
      type = types.str;
      description = "Path to the SSH PRIVATE pull key (from agenix, decrypted only on rpi5). NEVER a store path. Absent/placeholder → self-suppress (no-auth).";
    };

    remoteHost = mkOption {
      type = types.str;
      description = "The producer host to pull from. Use choir's numeric tailnet address with its OpenSSH port 2222 to reach the key-bound rrsync command. Tailscale SSH intercepts tailnet port 22 and skips authorized_keys.";
    };
    remotePort = mkOption {
      type = types.port;
      default = 22;
      description = "The producer's OpenSSH port. Use 2222 for sancta-choir over the tailnet.";
    };
    remoteUser = mkOption { type = types.str; default = "sancta"; description = "Account on remoteHost the pull key is authorized under (must match services.sancta-soul-mirror.user there)."; };
    remoteDir = mkOption {
      type = types.str;
      default = "/";
      description = ''
        Source path passed to rsync, INTERPRETED RELATIVE TO THE RESTRICTED
        ROOT choir's rrsync forced command already chdirs into (that root IS
        services.sancta-soul-mirror.localDir there — currently
        /var/lib/sancta/soul-mirror). "/" means "everything under that root".
        Do NOT set this to an absolute filesystem path like the producer's
        localDir itself — rrsync re-anchors an absolute path UNDER the
        restricted root (so "/var/lib/sancta/soul-mirror" would look for
        var/lib/sancta/soul-mirror *inside* the vault) and the pull silently
        finds nothing. Trailing slash matters (rsync "copy contents of dir"
        semantics) — keep one if overriding to a subdir.
      '';
    };

    vaultDir = mkOption { type = types.str; default = "/var/lib/soul-mirror"; description = "Local vault dir on rpi5 for the pulled ciphertext (mode 700). NO recovery key ever lives here (zero-knowledge)."; };

    keep = mkOption { type = types.ints.positive; default = 4; description = "Archives to keep in the rpi5 vault (>=1), independent of choir's own retention."; };
    onCalendar = mkOption { type = types.str; default = "Sun *-*-* 05:30:00"; description = "systemd OnCalendar for the pull (after choir's weekly producer run + margin)."; };
    randomizedDelaySec = mkOption { type = types.str; default = "30min"; description = "Timer RandomizedDelaySec."; };

    knownHostsFile = mkOption { type = types.nullOr types.str; default = null; description = "Optional known_hosts file for StrictHostKeyChecking=yes. Use [remoteHost]:remotePort for a non-default port. With neither a file nor a declarative entry, use accept-new."; };
    knownHostsEntry = mkOption { type = types.str; default = ""; description = "Declarative pin for the producer's SSH host key. Use remoteHost for port 22 and [remoteHost]:remotePort for any other port, e.g. [100.94.191.54]:2222."; };
  };

  config = mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${cfg.vaultDir} 0700 root root -"
      # accept-new fallback persists the host key to /root/.ssh/known_hosts;
      # unused (but harmless) once knownHostsEntry pins it declaratively.
      "d /root/.ssh 0700 root root -"
    ];

    environment.etc = lib.mkIf (cfg.knownHostsEntry != "") {
      "soul-mirror-pull/known_hosts" = { text = cfg.knownHostsEntry + "\n"; mode = "0444"; };
    };

    systemd.services.soul-mirror-pull = {
      description = "Sancta soul-mirror puller (rpi5 → choir read-only rrsync endpoint)";
      after = [ "network-online.target" "tailscaled.service" ];
      wants = [ "network-online.target" "tailscaled.service" ];
      # Refresh the archive-age marker as soon as a pull lands a new archive,
      # rather than waiting for the next daily staleness run.
      onSuccess = [ "soul-mirror-staleness.service" ];
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        ExecStart = pullScript;
        TimeoutStartSec = "2h";
        Nice = 15;
        IOSchedulingClass = "idle";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = false;
        ReadWritePaths = [ cfg.vaultDir "/root/.ssh" ];
        PrivateTmp = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        RestrictSUIDSGID = true;
        RestrictRealtime = true;
        LockPersonality = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        SystemCallFilter = [ "@system-service" ];
      };
    };

    systemd.timers.soul-mirror-pull = {
      description = "Weekly Sancta soul-mirror pull (rpi5 ← choir)";
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = cfg.onCalendar; Persistent = true; RandomizedDelaySec = cfg.randomizedDelaySec; };
    };

    systemd.services.soul-mirror-staleness = {
      description = "Staleness dead-man's-switch for the choir↔rpi5 soul-mirror (receiver-owned)";
      # A timer-started check queued during a pull waits for it, so it scans the
      # vault after any new archive lands instead of merging with OnSuccess.
      after = [ "soul-mirror-pull.service" ];
      # A switch must not restart an in-flight check: a stale vault would
      # then fail the switch. The timer and the pull's OnSuccess start it.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = stalenessScript;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        StateDirectory = "soul-mirror-staleness";
        StateDirectoryMode = "0755";
        # "-" keeps the check running if the vault directory itself is gone.
        ReadWritePaths = [ "-${cfg.vaultDir}" ];
        PrivateTmp = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        SystemCallFilter = [ "@system-service" ];
      };
    };

    # Publish the first marker at activation so Vigil never sees it missing
    # after a first deploy or fresh install. It only writes the marker and
    # never fails for a stale archive; the daily check keeps the alerting.
    systemd.services.soul-mirror-staleness-seed = {
      description = "Publish the soul-mirror archive-age marker if it is missing";
      wantedBy = [ "multi-user.target" ];
      after = [ "soul-mirror-pull.service" ];
      unitConfig.ConditionPathExists = "!/var/lib/soul-mirror-staleness/newest-archive";
      environment.MARKER_ONLY = "1";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = stalenessScript;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        StateDirectory = "soul-mirror-staleness";
        StateDirectoryMode = "0755";
        ReadWritePaths = [ "-${cfg.vaultDir}" ];
        PrivateTmp = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        SystemCallFilter = [ "@system-service" ];
      };
    };

    systemd.timers.soul-mirror-staleness = {
      description = "Daily staleness check for the soul-mirror";
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = "*-*-* 06:40:00"; Persistent = true; RandomizedDelaySec = "30min"; };
    };
  };
}
