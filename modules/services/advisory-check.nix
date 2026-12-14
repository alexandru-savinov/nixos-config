{ config, options, lib, pkgs, utils, ... }:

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
  # Integration data derived from the pinned Home Assistant source by
  # scripts/advisory-check-ha-components.py (its header says how to re-run it):
  # - bootstrap: CORE_INTEGRATIONS (homeassistant/bootstrap.py:149) and
  #   DEFAULT_INTEGRATIONS (bootstrap.py:206-237), which _get_domains
  #   (bootstrap.py:696-713) sets up whatever the configuration;
  # - platforms: the entity platforms (const.py `Platform`, defined in
  #   homeassistant/generated/entity_platforms.py) that integrations forward
  #   their entities to (tplink -> switch/sensor/light, met -> weather); no
  #   manifest lists them, so all of them count;
  # - dependencies: the "dependencies" of every
  #   homeassistant/components/*/manifest.json, which HA sets up first.
  # Line numbers are for HA 2025.11.3, the version recorded in the file. An
  # assertion below breaks eval when the HA version moves, until the file is
  # regenerated from the new source.
  haData = lib.importJSON ./advisory-check-ha-components.json;
  # Integrations used as `platform = "<name>";` anywhere in the config, e.g.
  # sensor = [ { platform = "rest"; } ]. Mirrors usedPlatforms in nixpkgs'
  # nixos/modules/services/home-automation/home-assistant.nix (lines 98-108 in
  # the pinned nixpkgs), which the HA module uses to pick components.
  # Like nixpkgs it collects every `platform` key, including automation trigger
  # platforms (state, time, template, sun, ...). That is deliberate: nixpkgs
  # enables those that are integrations (sun, template, time) the same way, and
  # an extra name can only add matches, never hide an alert. nixpkgs then keeps
  # only names that are real integrations; this list needs no such filter,
  # because a name that is no integration matches no alert.
  usedPlatforms = c:
    if lib.isDerivation c then
      [ ]
    else if builtins.isAttrs c then
      lib.optionals (c ? platform && builtins.isString c.platform) [ c.platform ]
      ++ lib.concatMap usedPlatforms (builtins.attrValues c)
    else if builtins.isList c then
      lib.concatMap usedPlatforms c
    else
      [ ];
  haConfig =
    if options.services.home-assistant.config.isDefined && config.services.home-assistant.config != null
    then config.services.home-assistant.config else { };
  # The HA integrations this host declares: extraComponents, the top-level keys of
  # the declarative config, integrations used as a platform inside it and custom
  # components (by domain), plus the bootstrap set and the entity platforms; then
  # every manifest dependency of those, transitively (default_config expands this
  # way too). An integration alert counts only for these; UI-only integrations are
  # not known at build time (a documented v1 limit).
  haDeclared =
    (config.services.home-assistant.extraComponents or [ ])
    ++ builtins.attrNames (lib.filterAttrs (_: v: v != null) haConfig)
    ++ usedPlatforms haConfig
    ++ map (c: c.domain) (config.services.home-assistant.customComponents or [ ]);
  haClosure = roots:
    map (x: x.key) (builtins.genericClosure {
      startSet = map (d: { key = d; }) roots;
      operator = x: map (d: { key = d; }) (haData.dependencies.${x.key} or [ ]);
    });
  haComponents =
    if haEnabled then
      lib.unique (haDeclared ++ lib.naturalSort (haClosure (haDeclared ++ haData.bootstrap ++ haData.platforms)))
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
        assertion = !haEnabled || haVersion == "" || haVersion == haData.haVersion;
        message = "services.advisory-check: Home Assistant is ${haVersion}, but modules/services/advisory-check-ha-components.json was derived from ${haData.haVersion}. Regenerate it from the new source with scripts/advisory-check-ha-components.py.";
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

      # At most 3 starts (the run plus 2 restarts) per 2 hours.
      startLimitIntervalSec = 7200;
      startLimitBurst = 3;

      serviceConfig = {
        Type = "oneshot";
        # systemd quoting: % and $ in an argument reach the script verbatim.
        ExecStart = utils.escapeSystemdExecArgs execArgs;
        # Up to 3 curl retries (30 s each at most) fit inside this.
        TimeoutStartSec = "180s";
        # Exit 10 means "findings": reported via status.json and the stamps, not
        # as a failed unit. 10 is a code no bash fatal error or coreutils failure
        # produces; 1 and 2 (any failure) fail the unit and are retried below.
        SuccessExitStatus = "10";
        Restart = "on-failure";
        RestartSec = "10min";
        MemoryMax = "256M";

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

    # One real run on every boot (and on first deploy). vigil's advisory-unit
    # contract reads the unit's last result, which systemd keeps in memory
    # only: after a reboot it has none until the unit runs again, and the
    # daily timer (Persistent= catches up only a missed elapse) can be most of
    # a day away. On first deploy it also creates the stamps the advisory-ok
    # and advisory-clean contracts read. Never a seeded stamp. --no-block: the
    # run neither holds up boot or a switch nor counts against it.
    # RemainAfterExit: it stays active after its start, so it runs once per
    # boot (and on the deploy that adds it), not on every switch, which would
    # fetch the feed again and spend advisory-check's start limit.
    systemd.services.advisory-check-boot-run = {
      description = "Start one advisory check at boot";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${config.systemd.package}/bin/systemctl start --no-block advisory-check.service";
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
