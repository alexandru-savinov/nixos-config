# One pinned static file served as a Tailscale Service (its own origin, tcp:443).
#
# The bytes are private and are NOT in this repo or its closure: CI builds choir's
# full toplevel, so a requireFile would turn the required build red on every PR,
# and a CI-only stub would make the tested closure differ from the deployed one.
# The file is placed by hand at <dir>/<sha256>.html (dir root:root 0700, file 0400)
# through the attended deploy route. The name is content-addressed, so a re-pin is
# a new name and a rollback is the old pin.
#
# The pin (sha256 + length) is not in this repo either: it is <pinDir>/current.json,
# root only. `svc-game-pin set|confirm|rollback|show` changes it and restarts only
# svc-game, so a game update needs no system installation. A release that is not
# confirmed within 15 minutes, or before a reboot, is undone. The service only reads
# the pin and has no built-in one: without a valid pin file nothing is served and
# the alert fires. scripts/svc-game-first-pin.sh writes the first pin before this
# module's first installation. A rollback to an older generation serves the pin
# built into that generation, so keep that game file on the host.
#
# The unit verifies length and sha256 before serving and uses `serve clear <svc>`
# to remove its own mapping. On a mismatch or a missing file it tries to clear
# the mapping and fails. tailscaled persists Serve config across reboots, so boot
# clears first. A timer re-verifies the file and any existing mapping. The boot
# unit clears the mapping on stop or failed start. Boot and verify share a lock,
# and boot waits for tailscaled to be Running before checking the file.
# Repeated Serve status failures trigger the verify alert without clearing the mapping.
#
# Accepted residuals
# Bytes changed after a check are served until the next check (root-only path).
# A mapping left by an unclean shutdown can be reachable briefly at boot before the boot clear.
# Serve writers on this host share one config ETag, so a concurrent write elsewhere can fail once (game writes retry 3x).
# A manual hold does not survive a restart. `serve clear` or `serve drain`
# by hand lasts only until the boot unit runs again, because that run
# republishes and re-advertises the service. The unit runs again on every
# reboot, and on any switch or rollback (the dead-man's included) whose
# rendered svc-game.service differs from the running one: a new svc-game.sh
# or svc-game-lib.sh, but also new tailscale, bash, jq, coreutils or util-linux
# store paths, or other module options. A switch or rollback that leaves
# that unit file unchanged does not re-run it (RemainAfterExit). A game
# update or its undoing restarts it too. The
# deploy proof records the state before a switch and re-applies a hold
# afterwards, so the service is reachable between the restart and the
# re-apply. No proof runs after a reboot or a dead-man's rollback, so
# nothing re-applies a hold then. That state is the `Services["svc:game"]`
# entry of `tailscale serve status --json`, and whether the service is in
# `AdvertiseServices` of `tailscale debug prefs` (drain removes it from
# there and keeps the mapping). For a lasting hold, set
# `sancta.svcGame.enable = false`. Disabling it, or rolling back to a
# generation without svc-game, stops the unit, and ExecStop clears the
# service; no verify timer remains. If the unit was already inactive or
# the clear failed, the mapping stays, so the deploy handoff then checks
# that `tailscale serve status --json | jq '.Services["svc:game"]'` is null.
# After 5 failed boot runs in an hour the unit stays failed (the alert has fired)
# until someone restarts it.
# The host must be approved for the service by hand in the admin console; the
# tailnet policy has no services auto-approver on purpose.
{ config, lib, pkgs, ... }:
let
  cfg = config.sancta.svcGame;
  env = {
    TS = "${cfg.tailscalePackage}/bin/tailscale";
    SVC = cfg.service;
    DIR = cfg.dir;
    PIN = "${cfg.pinDir}/current.json";
    LIB = "${./svc-game-lib.sh}";
    LOCK = "/run/svc-game.lock";
  };
  pinPath = [ pkgs.coreutils pkgs.jq pkgs.util-linux ];
  # The command and its two units run this with the same fixed environment.
  pinRun = pkgs.writeShellScript "svc-game-pin-run" ''
    export PATH=${lib.makeBinPath pinPath}
    export LIB=${env.LIB} PIN_DIR=${cfg.pinDir} GAME_DIR=${cfg.dir} LOCK=${env.LOCK}
    export SERVE=${./svc-game.sh} TS=${env.TS} SVC=${env.SVC}
    export WINDOW=${toString cfg.confirmSeconds} UPTIME=/proc/uptime BOOT_ID=/proc/sys/kernel/random/boot_id
    export CMD_LOCK=/run/svc-game-pin.lock
    export SYSTEMCTL=${config.systemd.package}/bin/systemctl
    export LOGGER=${pkgs.util-linux}/bin/logger
    export DEPLOY_PENDING=/root/deployx-pending DEPLOY_ARMED=/run/deploy-deadman-armed
    unset EXPECT_OWNER LOCKWAIT CMD_WAIT REVERT_WAIT READ_WAIT WAIT RETRY_SLEEP
    exec ${pkgs.bash}/bin/bash ${./svc-game-pin.sh} "$1"
  '';
  pinCommand = pkgs.writeShellScriptBin "svc-game-pin" ''
    if [ "$#" -ne 1 ]; then set -- ""; fi
    case "$1" in
      set|confirm|rollback|show) exec ${pinRun} "$1" ;;
      *) echo "usage: svc-game-pin set|confirm|rollback|show (set reads the release record on stdin)" >&2; exit 2 ;;
    esac
  '';
  script = mode: "${pkgs.bash}/bin/bash ${./svc-game.sh} ${mode}";
  common = {
    after = [ "tailscaled.service" ];
    wants = [ "tailscaled.service" ];
    environment = env;
    path = pinPath;
    onFailure = lib.optional (cfg.onFailureUnit != null) cfg.onFailureUnit;
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "300s";
    };
  };
in
{
  options.sancta.svcGame = {
    enable = lib.mkEnableOption "a pinned static file served as a Tailscale Service";
    service = lib.mkOption {
      type = lib.types.strMatching "svc:[a-z0-9-]+";
      default = "svc:game";
      description = "Tailscale Service name.";
    };
    dir = lib.mkOption {
      # One canonical level under /var/lib (a root-owned parent): no "//", "/./", "/../"
      # or trailing slash, so the path tailscaled stores equals the one verify compares,
      # and no user-writable parent can swap the directory.
      type = lib.types.strMatching "/var/lib/[a-z0-9][a-z0-9-]*";
      default = "/var/lib/svc-game";
      description = "Root-owned 0700 directory holding <sha256>.html, directly under /var/lib.";
    };
    pinDir = lib.mkOption {
      type = lib.types.strMatching "/var/lib/[a-z0-9][a-z0-9-]*";
      default = "/var/lib/svc-game-pin";
      description = "Root-owned 0700 directory holding the pin, its predecessor and the release log.";
    };
    confirmSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 900;
      description = "How long a game release may stay unconfirmed before it is undone.";
    };
    tailscalePackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.tailscale;
      defaultText = lib.literalExpression "pkgs.tailscale";
      description = "Package whose tailscale binary writes the Serve mapping.";
    };
    verifyInterval = lib.mkOption {
      type = lib.types.str;
      default = "15min";
      description = "How often the timer re-verifies the file and its Serve mapping.";
    };
    verifyStatusFailureThreshold = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = "Number of consecutive verification runs with unavailable Serve status before failing the verify unit.";
    };
    onFailureUnit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Unit started when verification or serving fails.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${cfg.dir} 0700 root root -"
      "d ${cfg.pinDir} 0700 root root -"
    ];
    environment.systemPackages = [ pinCommand ];

    # Boot run: clear first, then verify and serve. RemainAfterExit so a switch
    # does not re-run it needlessly; restartTriggers re-run it when a script changes.
    systemd.services.svc-game = common // {
      description = "Serve the pinned file as ${cfg.service} (boot run)";
      wantedBy = [ "multi-user.target" ];
      # An unconfirmed release is undone before the game starts. Wanted, not required:
      # if that unit fails, its alert fires and the pin on disk still decides.
      wants = common.wants ++ [ "svc-game-pin-boot.service" ];
      # The membrane writes the same Serve config ETag during boot.
      after = common.after ++ [ "sancta-membrane-serve.service" "svc-game-pin-boot.service" ];
      restartTriggers = [ ./svc-game.sh ./svc-game-lib.sh ];
      unitConfig = {
        StartLimitIntervalSec = 3600;
        StartLimitBurst = 5;
      };
      serviceConfig = common.serviceConfig // {
        RemainAfterExit = true;
        # Allow the 120s lock wait and three bounded clear attempts at shutdown.
        TimeoutStopSec = "200s";
        ExecStart = script "boot";
        ExecStop = script "stop";
        ExecStopPost = script "stop-post";
        Restart = "on-failure";
        RestartSec = "60s";
      };
    };

    systemd.services.svc-game-verify = common // {
      description = "Re-verify the pinned file behind ${cfg.service}";
      environment = env // {
        VERIFY_STATUS_FAILURE_THRESHOLD = toString cfg.verifyStatusFailureThreshold;
      };
      serviceConfig = common.serviceConfig // {
        ExecStart = script "verify";
        RuntimeDirectory = "svc-game-verify";
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = "yes";
      };
    };

    # RemainAfterExit is needed: svc-game wants this unit, so an inactive one would run on
    # the restart inside `svc-game-pin set` and undo that release. `set` refuses unless it is active.
    systemd.services.svc-game-pin-boot = {
      description = "Undo an unconfirmed game release before ${cfg.service} starts";
      wantedBy = [ "multi-user.target" ];
      before = [ "svc-game.service" ];
      onFailure = common.onFailure;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pinRun} boot";
        TimeoutStartSec = "300s";
      };
    };
    # `svc-game-pin set` starts this timer and `confirm` stops it. Nothing else starts it.
    systemd.timers.svc-game-pin-revert = {
      description = "Undo a game release that is not confirmed in time";
      timerConfig = {
        OnActiveSec = "${toString cfg.confirmSeconds}s";
        AccuracySec = "1s";
        RemainAfterElapse = false;
      };
    };
    systemd.services.svc-game-pin-revert = {
      description = "Undo the unconfirmed game release";
      onFailure = common.onFailure;
      unitConfig = {
        StartLimitIntervalSec = 7200;
        StartLimitBurst = 5;
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pinRun} revert";
        # Lock wait, then the game's restart and verify.
        TimeoutStartSec = "30min";
        Restart = "on-failure";
        RestartSec = "60s";
        # 3: a state the command did not make. Trying again cannot help.
        RestartPreventExitStatus = 3;
      };
    };
    systemd.timers.svc-game-verify = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = cfg.verifyInterval;
      };
    };
  };
}
