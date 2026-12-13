{ config, options, lib, pkgs, ... }:

let
  cfg = config.services.advisory-check;
  haEnabled = config.services.home-assistant.enable or false;
  haVersion =
    if haEnabled then
      (config.services.home-assistant.package.version or "")
    else
      "";
  # The HA integrations this host declares: extraComponents plus the top-level keys of
  # the declarative config. An integration alert counts only for these; UI-only
  # integrations are not known at build time (a documented v1 limit).
  haComponents =
    if haEnabled then
      lib.unique
        ((config.services.home-assistant.extraComponents or [ ])
          ++ lib.optionals (options.services.home-assistant.config.isDefined && config.services.home-assistant.config != null)
          (builtins.attrNames (lib.filterAttrs (_: v: v != null) config.services.home-assistant.config)))
    else
      [ ];
  execArgs =
    [
      "${pkgs.bash}/bin/bash"
      "${../../scripts/advisory-check.sh}"
      "--state-dir"
      "/var/lib/advisory-check"
      "--feed-url"
      cfg.feedUrl
      "--host"
      config.networking.hostName
    ]
    ++ lib.optionals (haVersion != "") [
      "--ha-version"
      haVersion
      "--components"
      (lib.concatStringsSep "," haComponents)
    ];
in
{
  options.services.advisory-check = {
    enable = lib.mkEnableOption "daily security advisory check";

    feedUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://alerts.home-assistant.io/alerts.json";
      description = "HTTPS URL of the Home Assistant alerts JSON feed.";
    };

    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "daily";
      description = "Systemd OnCalendar schedule for the advisory check timer.";
    };

    randomizedDelaySec = lib.mkOption {
      type = lib.types.str;
      default = "1h";
      description = "Randomized delay applied to the advisory check timer.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.advisory-check = {
      isSystemUser = true;
      group = "advisory-check";
      description = "Daily security advisory check";
    };
    users.groups.advisory-check = { };

    systemd.services.advisory-check = {
      description = "Check installed services against published security advisories";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [
        pkgs.coreutils
        pkgs.curl
        pkgs.jq
      ];

      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.escapeShellArgs execArgs;
        TimeoutStartSec = "60s";

        # A static user, not DynamicUser: DynamicUser puts StateDirectory under
        # /var/lib/private (0700 root), where vigil (non-root) cannot read the
        # stamps or status.json. The content is public alert data and status.
        User = "advisory-check";
        Group = "advisory-check";
        StateDirectory = "advisory-check";
        StateDirectoryMode = "0755";
        UMask = "0022";

        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        RestrictAddressFamilies = "AF_INET AF_INET6";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
      };
    };

    systemd.timers.advisory-check = {
      description = "Daily security advisory check";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
        RandomizedDelaySec = cfg.randomizedDelaySec;
      };
    };
  };
}
