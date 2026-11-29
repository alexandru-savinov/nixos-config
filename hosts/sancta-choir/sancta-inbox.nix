{ config, lib, pkgs, ... }:

let
  cfg = config.services.sancta-inbox;
  soul = "/var/lib/sancta/.claude";
  inbox = "${soul}/index/inbox";
  writer = "sancta-inbox";
  writerInbox = "/run/sancta-inbox-writer";
  writerMount = "run-sancta\\x2dinbox\\x2dwriter.mount";
  statusSocket = "/run/sancta-inbox-status.sock";
  setup = "sancta-inbox-setup.service";
  soulMount = "sancta-soul-mount.service";
  tools = import ./sancta-inbox-tools.nix { inherit pkgs inbox writerInbox; };
in
{
  options.services.sancta-inbox = {
    enable = lib.mkEnableOption "Sancta's acknowledged file inbox";
    publicKey = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Plain public key for the Mac inbox writer. Null leaves writer SSH access disabled.";
    };
    writerCommand = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = lib.getExe tools.write;
      internal = true;
    };
    diagCommand = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${lib.getExe pkgs.socat} -u UNIX-CONNECT:${statusSocket} STDOUT";
      internal = true;
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = config.services.sancta-soul-volume.enable
        && toString config.services.sancta-soul-volume.mountPoint == soul
        && config.services.sancta-soul-volume.owner == "sancta";
      message = "The Sancta inbox requires its encrypted soul volume at ${soul}.";
    }];

    users.groups.${writer} = { };
    users.groups.sancta-inbox-status = { };
    users.users.${writer} = {
      isSystemUser = true;
      group = writer;
      shell = cfg.writerCommand;
    };
    users.users.sancta.extraGroups = [ writer ];
    users.users.diag.extraGroups = [ "sancta-inbox-status" ];

    environment.systemPackages = [ tools.ack ];
    services.claudeCodeManagedSettings.sanctaInboxCommand = lib.getExe tools.hook;

    systemd.services.sancta-inbox-setup = {
      description = "Prepare the Sancta inbox on the encrypted soul";
      requires = [ soulMount ];
      after = [ soulMount ];
      unitConfig.AssertPathIsMountPoint = soul;
      script = ''
        ${pkgs.coreutils}/bin/install -d -m 3770 -g ${writer} ${inbox}
        ${pkgs.coreutils}/bin/install -d -m 0700 ${inbox}/reply ${inbox}/archive
        # Archive existing private receipts before the writer bind mounts.
        exec ${lib.getExe tools.cleanup}
      '';
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "sancta";
      };
    };

    # The SSH writer sees only the inbox subtree. The private home, soul and
    # index ancestors retain their existing ownership and permissions.
    systemd.mounts = [{
      what = inbox;
      where = writerInbox;
      options = "bind,nosuid,nodev,noexec";
      requires = [ soulMount setup ];
      after = [ soulMount setup ];
      bindsTo = [ soulMount ];
      partOf = [ soulMount ];
      mountConfig.DirectoryMode = "0700";
      # The source is prepared after the (service-backed) soul mount. Avoid
      # ordering this late bind before local-fs.target.
      unitConfig = {
        DefaultDependencies = false;
        AssertPathIsMountPoint = soul;
      };
      conflicts = [ "umount.target" ];
      before = [ "umount.target" ];
      wantedBy = [ "multi-user.target" ];
    }];

    systemd.paths.sancta-inbox-mark = {
      description = "Watch Sancta inbox for committed envelopes";
      bindsTo = [ writerMount ];
      after = [ writerMount ];
      partOf = [ writerMount ];
      unitConfig.DefaultDependencies = false;
      conflicts = [ "shutdown.target" ];
      before = [ "shutdown.target" ];
      pathConfig.PathChanged = inbox;
      wantedBy = [ "multi-user.target" ];
    };

    systemd.services.sancta-inbox-mark = {
      description = "Mark valid Sancta inbox envelopes delivered";
      # Order boot reconciliation after setup without reopening the soul on a timer tick.
      after = [ setup ];
      unitConfig.ConditionPathIsMountPoint = soul;
      unitConfig.ConditionPathExists = inbox;
      unitConfig.StartLimitIntervalSec = 0; # The path unit supplies its own trigger limit.
      # Reconcile envelopes that already exist when the watch starts.
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = "sancta";
        ExecStart = lib.getExe tools.mark;
        NoNewPrivileges = true;
      };
    };

    systemd.timers.sancta-inbox-mark = {
      description = "Reconcile Sancta inbox delivery after missed path events";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "minutely";
        AccuracySec = "1s";
      };
    };

    systemd.services.sancta-inbox-cleanup = {
      description = "Reconcile and bound the Sancta inbox archive";
      after = [ setup ];
      unitConfig.ConditionPathIsMountPoint = soul;
      unitConfig.ConditionPathExists = inbox;
      serviceConfig = {
        Type = "oneshot";
        User = "sancta";
        ExecStart = lib.getExe tools.cleanup;
        NoNewPrivileges = true;
      };
    };

    systemd.timers.sancta-inbox-cleanup = {
      description = "Run Sancta inbox retention daily";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
      };
    };

    systemd.sockets.sancta-inbox-status = {
      description = "Read-only Sancta inbox status for choir-diag";
      requires = [ setup ];
      after = [ soulMount setup ];
      bindsTo = [ soulMount ];
      partOf = [ soulMount ];
      unitConfig.DefaultDependencies = false;
      conflicts = [ "shutdown.target" ];
      before = [ "shutdown.target" ];
      wantedBy = [ "multi-user.target" ];
      socketConfig = {
        Accept = true;
        ListenStream = statusSocket;
        SocketUser = "sancta";
        SocketGroup = "sancta-inbox-status";
        SocketMode = "0660";
      };
    };

    systemd.services."sancta-inbox-status@" = {
      description = "Return Sancta inbox acknowledgement status";
      unitConfig.AssertPathIsMountPoint = soul;
      serviceConfig = {
        User = "sancta";
        ExecStart = lib.getExe tools.status;
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        ProtectSystem = "strict";
        NoNewPrivileges = true;
        RuntimeMaxSec = 15;
      };
    };
  };
}
