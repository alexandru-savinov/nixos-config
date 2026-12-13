{ config, options, lib, pkgs, ... }:

let
  cfg = config.services.advisory-check;
  haEnabled = config.services.home-assistant.enable or false;
  # With HA enabled an empty version is an assertion failure (below), never
  # "HA disabled": the script treats a missing --ha-version as "nothing to check".
  haVersion =
    if haEnabled then
      (config.services.home-assistant.package.version or "")
    else
      "";
  # Integrations default_config loads: the transitive closure of the
  # "dependencies" in homeassistant/components/*/manifest.json, starting from
  # default_config, read from the Home Assistant 2025.11.3 source (the version
  # pinned for rpi5-full when this list was written). An assertion below breaks
  # eval when the HA version moves, until this list is re-derived and the pin
  # (defaultConfigHaVersion) updated with it.
  defaultConfigHaVersion = "2025.11.3";
  defaultConfigComponents = [
    "api"
    "assist_pipeline"
    "auth"
    "bluetooth"
    "camera"
    "cloud"
    "config"
    "conversation"
    "device_automation"
    "dhcp"
    "diagnostics"
    "energy"
    "ffmpeg"
    "file"
    "file_upload"
    "frontend"
    "go2rtc"
    "history"
    "homeassistant_alerts"
    "http"
    "image_upload"
    "intent"
    "logbook"
    "lovelace"
    "media_source"
    "mobile_app"
    "my"
    "network"
    "onboarding"
    "person"
    "recorder"
    "repairs"
    "search"
    "ssdp"
    "stream"
    "stt"
    "sun"
    "system_log"
    "tag"
    "tts"
    "usage_prediction"
    "usb"
    "wake_word"
    "webhook"
    "websocket_api"
    "zeroconf"
    "zone"
  ];
  # The HA integrations this host declares: extraComponents, the top-level keys of
  # the declarative config, custom components (by domain), and what default_config
  # loads when it is declared. An integration alert counts only for these; UI-only
  # integrations are not known at build time (a documented v1 limit).
  haDeclared =
    (config.services.home-assistant.extraComponents or [ ])
    ++ lib.optionals (options.services.home-assistant.config.isDefined && config.services.home-assistant.config != null)
      (builtins.attrNames (lib.filterAttrs (_: v: v != null) config.services.home-assistant.config))
    ++ map (c: c.domain) (config.services.home-assistant.customComponents or [ ]);
  haComponents =
    if haEnabled then
      lib.unique (haDeclared ++ lib.optionals (builtins.elem "default_config" haDeclared) defaultConfigComponents)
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
    assertions = [
      {
        assertion = !haEnabled || haVersion != "";
        message = "services.advisory-check: Home Assistant is enabled but its package has no version; the advisory check would treat it as disabled.";
      }
      {
        assertion = !haEnabled || haVersion == "" || haVersion == defaultConfigHaVersion;
        message = "services.advisory-check: Home Assistant is ${haVersion}, but the default_config integration list in modules/services/advisory-check.nix was derived from ${defaultConfigHaVersion}. Re-derive the list from the new source and update defaultConfigHaVersion.";
      }
    ];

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
        SystemCallFilter = [ "@system-service" "~@privileged" "~@resources" ];
        MemoryDenyWriteExecute = true;
        ProtectKernelLogs = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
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
