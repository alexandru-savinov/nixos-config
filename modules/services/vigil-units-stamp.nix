# vigil-units-stamp: "no failed systemd unit" as a stamp file that vigil's
# `units-failed` contract reads with a plain `age` check.
#
# vigil executes no commands (cmdAllow = []), so it cannot list failed units
# itself. This oneshot does, on a five-minute timer, under its own system
# account (listing units over D-Bus needs no privilege):
#   - no failed unit: the stamp's mtime becomes now;
#   - any failed unit: the stamp's mtime becomes epoch + 1 s, so vigil reads
#     picat on its next tick, and the journal names the units;
#   - the stamp unit itself stops running: the stamp ages past the contract's
#     prag, so a dead stamp is an alarm too.
# Units in `ignoreUnits` have a failed state that is already their own alarm.
# They are named in the journal but do not touch the stamp: otherwise one long-lived
# red unit would hide the next failure behind an incident that is already open.
# The directory is 0755 so the vigil account can stat the stamp; it needs no
# read bit on the file.
{ config, lib, pkgs, ... }:

let
  inherit (lib) mkEnableOption mkIf;
  cfg = config.services.vigil-units-stamp;
  stateDir = "vigil-units";
  ignored = pkgs.writeText "vigil-units-ignored" (lib.concatMapStrings (unit: unit + "\n") cfg.ignoreUnits);
  script = pkgs.writeShellScript "vigil-units-stamp" ''
    set -euo pipefail
    stamp="$STATE_DIRECTORY/no-failed-units"
    tmp="$STATE_DIRECTORY/.no-failed-units.tmp"
    all=$(${pkgs.systemd}/bin/systemctl list-units --state=failed --all --no-legend --plain \
      | ${pkgs.gawk}/bin/awk '{print $1}')
    failed=""
    for unit in $all; do
      if ${pkgs.gnugrep}/bin/grep -Fxq -- "$unit" ${ignored}; then
        echo "ignored: $unit"
      else
        failed="$failed $unit"
      fi
    done
    ${pkgs.coreutils}/bin/touch "$tmp"
    if [ -z "$failed" ]; then
      echo "no failed units"
    else
      for unit in $failed; do echo "failed: $unit"; done
      ${pkgs.coreutils}/bin/touch -d @1 "$tmp"
    fi
    ${pkgs.coreutils}/bin/mv -fT -- "$tmp" "$stamp"
  '';
in
{
  options.services.vigil-units-stamp = {
    enable = mkEnableOption "the failed-units stamp read by vigil's units-failed contract";
    ignoreUnits = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[^[:space:]]+\\.[a-z]+");
      default = [ ];
      example = [ "backup-deadman.service" ];
      description = "Full unit names whose failed state is reported elsewhere and must not age the stamp.";
    };
  };

  config = mkIf cfg.enable {
    users.groups.vigil-units = { };
    users.users.vigil-units = { isSystemUser = true; group = "vigil-units"; };

    systemd.services.vigil-units-stamp = {
      description = "Stamp for vigil: no failed systemd unit";
      serviceConfig = {
        Type = "oneshot";
        User = "vigil-units";
        Group = "vigil-units";
        ExecStart = script;
        StateDirectory = stateDir;
        StateDirectoryMode = "0755";
        UMask = "0077";
        TimeoutStartSec = "1min";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateNetwork = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        RestrictRealtime = true;
        LockPersonality = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        CapabilityBoundingSet = "";
      };
    };

    systemd.timers.vigil-units-stamp = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "3min"; OnUnitActiveSec = "5min"; AccuracySec = "30s"; };
    };
  };
}
