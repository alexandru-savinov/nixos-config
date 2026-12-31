# Module evaluation tests — verify NixOS modules evaluate correctly
# without needing to build derivations or spin up VMs.
#
# These tests catch:
#   - Import errors (typos, missing files)
#   - Type mismatches (wrong option types)
#   - Broken assertions (security checks, dependency validation)
#   - Incorrect mkIf conditional logic
#
# How it works:
#   Each test evaluates a minimal NixOS config that imports one module,
#   enables it with the minimum required options, and forces evaluation
#   of config.system.build.toplevel.drvPath. This resolves all module
#   system merging without actually building anything.
#
# Run: nix build .#checks.<system>.module-eval
#
# Called from flake.nix with: { pkgs, nixpkgs, self }

{ pkgs
, nixpkgs
, self
,
}:

let
  system = pkgs.system;
  # n8n runs on the Pi; its fixtures evaluate against the Pi's nixpkgs
  # (nixos-raspberrypi) as well as the root one.
  n8nNixpkgs = [ nixpkgs self.inputs.nixos-raspberrypi.inputs.nixpkgs ];

  # Evaluate a NixOS config with the given modules and specialArgs.
  # Returns the fully-merged config attrset.
  evalConfig =
    { modules
    , specialArgs ? { }
      # A module that only runs on the Pi is evaluated against the Pi's
      # nixpkgs (the nixos-raspberrypi base), not this flake's root nixpkgs.
    , nixpkgsFor ? nixpkgs
    ,
    }:
    (nixpkgsFor.lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit self;
      }
      // specialArgs;
      modules = [
        # Minimal base so the module system doesn't complain about
        # missing boot.loader / fileSystems / etc.
        (
          { lib, ... }:
          {
            boot.loader.grub.enable = lib.mkDefault false;
            fileSystems."/" = lib.mkDefault {
              device = "/dev/sda1";
              fsType = "ext4";
            };
            system.stateVersion = lib.mkDefault "25.11";
            nixpkgs.hostPlatform = lib.mkDefault system;
            # The hosts get `pkgs.unstable` from flake.nix's
            # unstableOverlayModule. Tests alias it to stable pkgs: they
            # check option merging, and importing nixos-unstable per test
            # would only add eval cost.
            nixpkgs.overlays = [ (final: prev: { unstable = prev; }) ];
            nixpkgs.config.allowUnfree = true;
          }
        )
      ]
      ++ modules;
    }).config;

  # Force-evaluate a config down to its toplevel derivation path.
  # This triggers all assertions and option merging.
  forceEval = config: builtins.seq config.system.build.toplevel.drvPath true;

  # Check that evaluation succeeds (module is valid with given config).
  # Does NOT wrap with tryEval — if evaluation fails, the raw Nix error
  # propagates with full context (option path, assertion message, etc.).
  shouldEval =
    name: args:
    let
      config = evalConfig args;
    in
    builtins.addErrorContext "in test '${name}'" (forceEval config);

  # Check that evaluation fails (assertion should fire for bad config).
  shouldFail =
    name: args:
    let
      config = evalConfig args;
      result = builtins.tryEval (forceEval config);
    in
    if !result.success then
      true
    else
      builtins.throw "FAIL: ${name} — expected assertion failure but evaluation succeeded";

  socPageTestSecret = "sancta-soc-page-test-credential";
  socPageChoirWithSecret = name: self.nixosConfigurations.sancta-choir.extendModules {
    modules = [{ services.sancta-soc-page.githubTokenSecret = nixpkgs.lib.mkForce name; }];
  };
  socPageChoirWithTestSecret = socPageChoirWithSecret socPageTestSecret;

  # The SOC page's daily rebuild. Shape only: tests/sancta-soc-page.nix
  # drives the wrapper's promotion rule in both directions.
  checkSocPageChoirWiring = host:
    let
      inherit (nixpkgs) lib;
      inherit (host) pkgs;
      choir = host.config;
      tokenEnabled = choir.services.sancta-soc-page.githubTokenSecret != null;
      svc = choir.systemd.services.sancta-soc-page;
      timer = choir.systemd.timers.sancta-soc-page;
      soulRoot = toString choir.services.sancta-soul-volume.mountPoint;
      indexRoot = "${soulRoot}/index";
      galleryDir = "${indexRoot}/gallery";
      env = svc.serviceConfig.Environment or [ ];
      execStart = toString (svc.serviceConfig.ExecStart or "");
      rw = svc.serviceConfig.ReadWritePaths or [ ];
      families = svc.serviceConfig.RestrictAddressFamilies or [ ];
      pathHas = pname: nixpkgs.lib.any (p: (p.pname or "") == pname) (svc.path or [ ]);
      dirs = lib.splitString ":" (svc.environment.PATH or "");
      credentialGh = lib.findFirst
        (p: (p.meta.mainProgram or "") == "gh" && lib.hasInfix "sancta-soc-page-gh.sh" (p.text or ""))
        null
        (svc.path or [ ]);
      profileProbes = lib.findFirst (p: (p.name or "") == "sancta-soc-page-probes") null (svc.path or [ ]);
      credentialDirs = lib.splitString ":" (lib.makeBinPath [
        credentialGh
        pkgs.nodejs
        choir.systemd.package
        pkgs.iproute2
        choir.services.tailscale.package
        pkgs.util-linux
        pkgs.jq
        pkgs.coreutils
        pkgs.git
        pkgs.findutils
        pkgs.gnugrep
        pkgs.gnused
        profileProbes
      ]);
      checks = {
        # Every input is on the soul volume: skipped, not red, without it.
        hasMountCondition = (svc.unitConfig.ConditionPathIsMountPoint or null) == soulRoot;
        hasMountRequires = builtins.elem "sancta-soul-mount.service" (svc.requires or [ ]);
        hasMountAfter = builtins.elem "sancta-soul-mount.service" (svc.after or [ ]);
        alertsOnFailure = (svc.onFailure or [ ]) == [ "sancta-soul-mirror-alert@%N.service" ];
        runsAsSancta = (svc.serviceConfig.User or "") == "sancta";
        isOneshot = (svc.serviceConfig.Type or "") == "oneshot";

        # The store-backed wrapper, so unit-script-refs sees it and
        # tests/sancta-soc-page.nix drives exactly this string.
        execIsStoreWrapper =
          nixpkgs.lib.hasPrefix builtins.storeDir execStart
          && nixpkgs.lib.hasSuffix "sancta-soc-page.sh" execStart;

        # Promotes into the directory the gallery SERVES, not a copy of it.
        outIsServedGallery =
          builtins.elem "SANCTA_SOC_OUT_DIR=${galleryDir}" env
          && toString choir.services.sancta-gallery.galleryDir == galleryDir;
        indexInEnv = builtins.elem "SANCTA_SOC_INDEX=${indexRoot}" env;
        # Legacy gh finds its auth under the service user's HOME.
        homeInEnv =
          if tokenEnabled then
            builtins.filter (v: lib.hasPrefix "HOME=" v || lib.hasPrefix "GH_CONFIG_DIR=" v) env == [
              "HOME=/run/sancta-soc-page"
              "GH_CONFIG_DIR=/run/sancta-soc-page"
            ]
            && (svc.serviceConfig.RuntimeDirectory or "") == "sancta-soc-page::ro"
            && (svc.serviceConfig.RuntimeDirectoryMode or "") == "0700"
            && lib.all (home: builtins.elem "-${home}/.config/gh" (svc.serviceConfig.InaccessiblePaths or [ ])) [
              (builtins.dirOf soulRoot)
              choir.users.users.${svc.serviceConfig.User}.home
            ]
          else
            builtins.elem "HOME=${builtins.dirOf soulRoot}" env;

        # Writable: the gallery (stage + rename) and the history file, and
        # nothing wider. The soul root or index/ itself must never appear.
        writableExact = rw == [ galleryDir "-${indexRoot}/soc-history.jsonl" ];
        strictSystem = (svc.serviceConfig.ProtectSystem or null) == "strict";

        # gh needs INET; `ss` needs NETLINK. Without NETLINK the listener
        # panel reads "unread" and the unit still exits 0.
        hasNetwork = builtins.elem "AF_INET" families && builtins.elem "AF_INET6" families;
        hasNetlink = builtins.elem "AF_NETLINK" families;

        # Credential PATH admits only the pinned packages and probe directory.
        pathHasTools =
          if tokenEnabled then
            credentialGh != null && profileProbes != null
            && builtins.head dirs == "${credentialGh}/bin"
            && lib.sort builtins.lessThan dirs == lib.sort builtins.lessThan credentialDirs
          else
            pathHas "nodejs" && pathHas "gh" && pathHas "iproute2" && pathHas "jq" && pathHas "util-linux";
        # The installed-tools probe in soc.mjs reads $PATH. The profile entries
        # follow the pinned tools. Credential mode exposes only the probe links.
        # Check the rendered PATH because NixOS appends defaults to `path`.
        systemProfileAfterPinned =
          if tokenEnabled then
            profileProbes != null && lib.last dirs == "${profileProbes}/bin"
            && lib.hasInfix "for tool in lynis aide nmap; do" (profileProbes.buildCommand or "")
            && lib.hasInfix ''ln -s "/run/current-system/sw/bin/$tool" "$out/bin/$tool"'' (profileProbes.buildCommand or "")
          else
            let
              # Index of the first entry matching pred, or null.
              at =
                pred:
                let
                  m = nixpkgs.lib.findFirst (x: pred x.v) null (nixpkgs.lib.imap0 (i: v: { inherit i v; }) dirs);
                in
                if m == null then null else m.i;
              sys = at (d: d == "/run/current-system/sw/bin");
              node = at (d: nixpkgs.lib.hasInfix "-nodejs-" d && nixpkgs.lib.hasSuffix "/bin" d);
              gh = at (d: nixpkgs.lib.hasInfix "-gh-" d && nixpkgs.lib.hasSuffix "/bin" d);
            in
            sys != null && node != null && gh != null && node < sys && gh < sys;

        dailyCatchUp =
          (timer.timerConfig.Persistent or false) == true
          && (timer.timerConfig.RandomizedDelaySec or null) != null
          && builtins.elem "timers.target" (timer.wantedBy or [ ]);

        statuslineSurfaced = builtins.elem "sancta-soc-page.service" choir.services.sancta-statusline-refresh.units;
      };
      failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
    in
    if failed == [ ] then
      true
    else
      builtins.throw "FAIL: sancta-choir soc-page wiring — failed checks: ${builtins.toJSON failed}";

  # ── Test definitions ──────────────────────────────────────────────

  tests = {
    unifi-syslog = import ./unifi-syslog-module.nix {
      inherit self;
      lib = nixpkgs.lib;
    };
    vigil-module = import ./vigil-module.nix {
      inherit evalConfig shouldFail self;
      lib = nixpkgs.lib;
    };

    # ── Qdrant ────────────────────────────────────────────────────
    qdrant-minimal = shouldEval "qdrant: minimal config" {
      modules = [
        ../modules/services/qdrant.nix
        {
          services.qdrant-tailscale.enable = true;
          services.qdrant-tailscale.tailscaleServe.enable = false;
        }
      ];
    };

    qdrant-on-disk = shouldEval "qdrant: on-disk storage" {
      modules = [
        ../modules/services/qdrant.nix
        {
          services.qdrant-tailscale.enable = true;
          services.qdrant-tailscale.storage.onDisk = true;
          services.qdrant-tailscale.tailscaleServe.enable = false;
        }
      ];
    };

    qdrant-disabled = shouldEval "qdrant: disabled" {
      modules = [
        ../modules/services/qdrant.nix
        { services.qdrant-tailscale.enable = false; }
      ];
    };

    # ── Gatus ─────────────────────────────────────────────────────
    gatus-minimal = shouldEval "gatus: minimal config" {
      modules = [
        ../modules/services/gatus.nix
        {
          services.gatus-tailscale.enable = true;
          services.gatus-tailscale.tailscaleServe.enable = false;
        }
      ];
    };

    gatus-with-endpoint = shouldEval "gatus: with endpoint" {
      modules = [
        ../modules/services/gatus.nix
        {
          services.gatus-tailscale = {
            enable = true;
            tailscaleServe.enable = false;
            endpoints = {
              test-health = {
                name = "Test Health";
                url = "http://127.0.0.1:8080/health";
                interval = "60s";
                conditions = [ "[STATUS] == 200" ];
              };
            };
          };
        }
      ];
    };

    gatus-with-suite = shouldEval "gatus: with suite" {
      modules = [
        ../modules/services/gatus.nix
        {
          services.gatus-tailscale = {
            enable = true;
            tailscaleServe.enable = false;
            suites = {
              test-suite = {
                name = "Test Suite";
                endpoints = [
                  {
                    name = "step-1";
                    url = "http://127.0.0.1:8080/api/test";
                    conditions = [ "[STATUS] == 200" ];
                    store = {
                      response_id = "[BODY].id";
                    };
                  }
                  {
                    name = "step-2";
                    url = "http://127.0.0.1:8080/api/test/[CONTEXT].response_id";
                    conditions = [ "[STATUS] == 200" ];
                  }
                ];
              };
            };
          };
        }
      ];
    };

    gatus-disabled = shouldEval "gatus: disabled" {
      modules = [
        ../modules/services/gatus.nix
        { services.gatus-tailscale.enable = false; }
      ];
    };

    # ── NixFrame ──────────────────────────────────────────────────
    nixframe-minimal = shouldEval "nixframe: minimal config" {
      modules = [
        ../modules/services/nixframe.nix
        { services.nixframe.enable = true; }
      ];
    };

    nixframe-with-weather = shouldEval "nixframe: with weather" {
      modules = [
        ../modules/services/nixframe.nix
        {
          services.nixframe = {
            enable = true;
            weather.enable = true;
          };
        }
      ];
    };

    nixframe-with-calendar = shouldEval "nixframe: with calendar" {
      modules = [
        ../modules/services/nixframe.nix
        {
          services.nixframe = {
            enable = true;
            calendar.enable = true;
            calendar.credentialsFile = "/run/secrets/caldav";
          };
        }
      ];
    };

    nixframe-disabled = shouldEval "nixframe: disabled" {
      modules = [
        ../modules/services/nixframe.nix
        { services.nixframe.enable = false; }
      ];
    };

    # ── Backup-pull ───────────────────────────────────────────────
    backup-pull-minimal = shouldEval "backup-pull: minimal config" {
      modules = [
        ../modules/services/backup-pull.nix
        {
          services.backup-pull = {
            enable = true;
            remoteHost = "test-host";
            remotePaths = [ "/var/lib/data" ];
            sshKeyFile = "/run/secrets/ssh-key";
            resticPasswordFile = "/run/secrets/restic-pw";
          };
        }
      ];
    };

    backup-pull-disabled = shouldEval "backup-pull: disabled" {
      modules = [
        ../modules/services/backup-pull.nix
        { services.backup-pull.enable = false; }
      ];
    };

    # ── n8n ───────────────────────────────────────────────────────
    n8n-minimal = shouldEval "n8n: minimal config" {
      modules = [
        ../modules/services/n8n.nix
        {
          services.n8n-tailscale = {
            enable = true;
            encryptionKeyFile = "/run/secrets/n8n-encryption-key";
            tailscaleServe.enable = false;
          };
        }
      ];
    };

    n8n-missing-encryption-key-rejected = shouldFail "n8n: missing encryption key rejected" {
      modules = [
        ../modules/services/n8n.nix
        {
          services.n8n-tailscale = {
            enable = true;
            tailscaleServe.enable = false;
            # encryptionKeyFile intentionally omitted — assertion should fire
          };
        }
      ];
    };

    n8n-with-encryption-key = shouldEval "n8n: with encryption key" {
      modules = [
        ../modules/services/n8n.nix
        {
          services.n8n-tailscale = {
            enable = true;
            encryptionKeyFile = "/run/secrets/n8n-encryption-key";
            tailscaleServe.enable = false;
          };
        }
      ];
    };

    n8n-nix-store-secret-rejected = shouldFail "n8n: nix-store secret rejected" {
      modules = [
        ../modules/services/n8n.nix
        {
          services.n8n-tailscale = {
            enable = true;
            encryptionKeyFile = "/nix/store/fake-hash-secret";
            tailscaleServe.enable = false;
          };
        }
      ];
    };

    # Daily advisory check: hardened unit, daily persistent timer, and the running HA
    # version and declared components wired in from config.
    advisory-check =
      let
        inherit (nixpkgs) lib;
        # advisory-check runs only on rpi5-full, whose Home Assistant comes from
        # the nixos-raspberrypi nixpkgs; the version assertion is about that one.
        mk = extra: evalConfig {
          nixpkgsFor = self.inputs.nixos-raspberrypi.inputs.nixpkgs;
          modules = [
            ../modules/services/advisory-check.nix
            { networking.hostName = "advisory-test"; services.advisory-check.enable = true; }
            extra
          ];
        };
        withHa = mk { services.home-assistant = { enable = true; extraComponents = [ "roborock" ]; config = { }; }; };
        noHa = mk { };
        # default_config is expanded to the integrations it loads; custom components count.
        withDefault = mk { services.home-assistant = { enable = true; extraComponents = [ "default_config" ]; config = { }; }; };
        withCustom = mk {
          services.home-assistant = {
            enable = true;
            config = { };
            customComponents = [ pkgs.home-assistant-custom-components.adaptive_lighting ];
          };
        };
        # HA enabled with no version: an assertion, never "HA disabled".
        noVersion = mk {
          services.home-assistant = {
            enable = true;
            config = { };
            package = withHa.services.home-assistant.package // { version = ""; };
          };
        };
        # A HA version other than the one defaultConfigComponents was derived from.
        bumped = mk {
          services.home-assistant = {
            enable = true;
            config = { };
            package = withHa.services.home-assistant.package // { version = "2099.1.0"; };
          };
        };
        advisoryAssertFails = c: builtins.filter (a: !a.assertion && lib.hasInfix "advisory-check" a.message) c.assertions;
        # ExecStart words with shell (') or systemd (") quoting removed; no argument
        # in these configs contains a space.
        argsOf = c:
          map (w: lib.removePrefix "'" (lib.removeSuffix "'" (lib.removePrefix "\"" (lib.removeSuffix "\"" w))))
            (lib.splitString " " (toString c.systemd.services.advisory-check.serviceConfig.ExecStart));
        argAfter = flag: c:
          let
            ws = argsOf c;
            i = lib.lists.findFirstIndex (w: w == flag) null ws;
          in
          if i == null then null else builtins.elemAt ws (i + 1);
        componentsOf = c: let v = argAfter "--components" c; in if v == null then [ ] else lib.splitString "," v;
        # Integrations HA loads at bootstrap whatever the config, and the transitive
        # manifest dependencies of declared ones.
        withDeps = mk { services.home-assistant = { enable = true; extraComponents = [ "tplink" "zha" ]; config = { }; }; };
        withRest = mk {
          services.home-assistant = {
            enable = true;
            config.sensor = [{ platform = "rest"; resource = "https://example.invalid/"; }];
            config.switch = [{ platform = "command_line"; }];
          };
        };
        # systemd expands % and $ in ExecStart; the URL must reach the script verbatim.
        withOddUrl = mk {
          services.advisory-check.feedUrl = "https://alerts.home-assistant.io/a%20b$c";
          services.home-assistant = { enable = true; config = { }; };
        };
        svc = withHa.systemd.services.advisory-check;
        sc = svc.serviceConfig;
        tc = withHa.systemd.timers.advisory-check.timerConfig;
        exec = toString sc.ExecStart;
        checks = {
          evalsWithHa = forceEval withHa;
          evalsWithoutHa = forceEval noHa;
          hardened = sc.Type == "oneshot" && sc.StateDirectory == "advisory-check"
            && sc.ProtectSystem == "strict" && sc.ProtectHome == true && sc.PrivateTmp == true
            && sc.NoNewPrivileges == true && sc.RestrictAddressFamilies == "AF_INET AF_INET6"
            && (sc ? TimeoutStartSec) && !(sc ? EnvironmentFile);
          # The stamps and status.json are read by vigil (a non-root user), so the state
          # must not sit under /var/lib/private: a static system user, no DynamicUser,
          # and a world-readable state directory (public alert data only).
          staticUser = !(sc.DynamicUser or false) && (sc.User or null) == "advisory-check"
            && (sc.Group or null) == "advisory-check"
            && (withHa.users.users ? advisory-check) && withHa.users.users.advisory-check.isSystemUser
            && withHa.users.users.advisory-check.group == "advisory-check"
            && (withHa.users.groups ? advisory-check);
          stateDirReadable = (sc.StateDirectoryMode or null) == "0755";
          timer = builtins.elem "timers.target" withHa.systemd.timers.advisory-check.wantedBy
            && tc.Persistent == true && (tc ? OnCalendar) && (tc ? RandomizedDelaySec);
          haVersionWired = argAfter "--ha-version" withHa == withHa.services.home-assistant.package.version;
          componentsWired = lib.hasInfix "roborock" exec;
          noHaNoVersion = !(lib.hasInfix "--ha-version" (toString noHa.systemd.services.advisory-check.serviceConfig.ExecStart));
          # An alert for mobile_app (a default_config integration) applies when
          # default_config is declared: the expanded set reaches --components.
          defaultConfigExpanded = builtins.all (c: builtins.elem c (componentsOf withDefault))
            [ "default_config" "mobile_app" "cloud" "bluetooth" "http" "stream" "webhook" "zeroconf" "recorder" ];
          # A HA bump breaks eval until the default_config list is re-derived.
          haVersionPinned = builtins.any (a: lib.hasInfix "2025.11.3" a.message) (advisoryAssertFails bumped)
            && advisoryAssertFails withHa == [ ] && advisoryAssertFails withDefault == [ ];
          # An alert for backup (loaded at bootstrap, not via default_config) applies.
          bootstrapIncluded = builtins.all (c: builtins.elem c (componentsOf withHa))
            [
              "homeassistant"
              "persistent_notification"
              "backup"
              "automation"
              "script"
              "scene"
              "logger"
              "system_health"
              "application_credentials"
              "hardware"
              "input_boolean"
              "input_text"
              "timer"
            ];
          extraComponentDepsExpanded = builtins.all (c: builtins.elem c (componentsOf withDeps))
            [ "tplink" "zha" "network" "ffmpeg" "stream" "http" "file_upload" "homeassistant_hardware" ];
          systemdEscaped = lib.hasInfix "%%20" (toString withOddUrl.systemd.services.advisory-check.serviceConfig.ExecStart)
            && lib.hasInfix "$$c" (toString withOddUrl.systemd.services.advisory-check.serviceConfig.ExecStart);
          # Findings (exit 10, a code no bash fatal error produces) are reported via
          # status.json and the stamps, not as a failed unit; 1 and 2 stay failures.
          findingNotFailure = toString (sc.SuccessExitStatus or "") == "10";
          # Entity platforms (homeassistant/const.py Platform) count: tplink forwards
          # to switch/sensor/light, met to weather.
          platformsIncluded = builtins.all (c: builtins.elem c (componentsOf withHa))
            [ "switch" "sensor" "light" "weather" "binary_sensor" "climate" ];
          # Integrations used as `platform = "...";` anywhere in the config count.
          nestedPlatformsIncluded = builtins.all (c: builtins.elem c (componentsOf withRest)) [ "rest" "command_line" ];
          memoryBounded = (sc.MemoryMax or null) == "256M";
          restartsOnFailure = (sc.Restart or null) == "on-failure" && (sc ? RestartSec)
            && (svc.startLimitBurst or null) != null && (svc.startLimitIntervalSec or null) != null;
          customComponentsDeclared = builtins.elem "adaptive_lighting" (componentsOf withCustom);
          emptyVersionAsserts = builtins.any (a: !a.assertion && lib.hasInfix "advisory-check" a.message) noVersion.assertions;
          extraHardening = (sc.SystemCallFilter or null) == [ "@system-service" "~@privileged" "~@resources" ]
            && (sc.MemoryDenyWriteExecute or null) == true && (sc.ProtectKernelLogs or null) == true
            && (sc.ProtectClock or null) == true && (sc.ProtectHostname or null) == true
            && (sc.ProtectProc or null) == "invisible";
        };
        failed = builtins.attrNames (lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then true
      else builtins.throw "FAIL: advisory-check — failed checks: ${builtins.toJSON failed}";

    # A failed or stopped SOC page rebuild reaches vigil: the unit's ExecStopPost writes a
    # stamp outside /var/lib/sancta, and the soc-page contract ages it.
    sancta-soc-page-stamp-contract =
      let
        choir = self.nixosConfigurations.sancta-choir.config;
        stampPath = choir.services.sancta-soc-page.stampPath;
        sc = choir.systemd.services.sancta-soc-page.serviceConfig;
        # First deploy: no stamp exists until the page has run once, and the
        # timer's first OnCalendar can be a day away. The trigger starts one
        # real run (never a seeded stamp) only while the stamp is absent.
        first = choir.systemd.services.sancta-soc-page-first-run or { };
        contract = builtins.fromTOML (builtins.readFile ../hosts/sancta-choir/vigil-contracts/soc-page.toml);
        checks = {
          firstRunWanted = builtins.elem "multi-user.target" (first.wantedBy or [ ]);
          firstRunCondition = (first.unitConfig.ConditionPathExists or null) == "!${stampPath}";
          firstRunStartsPage = (first.serviceConfig.Type or null) == "oneshot"
            && builtins.match "/nix/store/[^ ]+/bin/systemctl start --no-block sancta-soc-page[.]service"
            (toString (first.serviceConfig.ExecStart or "")) != null;
          # The page itself stays timer-only: wanted by multi-user.target it
          # would rerun on every switch and boot, not once.
          pageTimerOnly = !(builtins.elem "multi-user.target" (choir.systemd.services.sancta-soc-page.wantedBy or [ ]));
          stampPathOption = stampPath == "/var/lib/sancta-soc-page/last-success";
          stateDir = (sc.StateDirectory or null) == "sancta-soc-page" && (sc.StateDirectoryMode or null) == "0755";
          execStopPost = builtins.any (e: nixpkgs.lib.hasSuffix "sancta-soc-page-stamp.sh" (toString e)) (nixpkgs.lib.toList (sc.ExecStopPost or [ ]));
          stampEnv = builtins.elem "SANCTA_SOC_STAMP=${stampPath}" (sc.Environment or [ ]);
          contractAge = contract.contract.verifica == "age" && contract.contract.prag == "26h";
          contractTinta = contract.contract.tinta == stampPath;
        };
        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then true
      else builtins.throw "FAIL: sancta-soc-page stamp contract — failed checks: ${builtins.toJSON failed}";

    # The state directory is private to the service user (Mythos G 12-08 item 5,
    # SOC 12-11 item 3). Shape only: tests/n8n-declarative.nix checks the modes
    # on a fresh VM, with community packages on (the .n8n/nodes handoff).
    n8n-state-dir-private =
      # n8n runs on the Pi (vendor nixpkgs); choir's gated n8n uses the root one.
      builtins.all
        (nixpkgsFor:
          let
            inherit (nixpkgs) lib;
            cfg = evalConfig {
              inherit nixpkgsFor;
              modules = [
                ../modules/services/n8n.nix
                {
                  services.n8n-tailscale = {
                    enable = true;
                    encryptionKeyFile = "/run/secrets/n8n-encryption-key";
                    tailscaleServe.enable = false;
                    communityPackages = [ "n8n-nodes-example" ];
                    adminPasswordFile = "/run/secrets/n8n-admin-password";
                    workflows = [ "/etc/n8n-test-workflow.json" ];
                  };
                }
              ];
            };
            sc = cfg.systemd.services.n8n.serviceConfig;
            # The root setup script (n8n-setup.service ExecStart), exposed as setupScript.
            setup = cfg.services.n8n-tailscale.setupScript or null;
            pre = if setup == null then "" else setup.text or "";
            preWired = setup != null && builtins.elem (toString setup) (map toString (lib.toList (cfg.systemd.services.n8n-setup.serviceConfig.ExecStart or [ ])));
            rules = cfg.systemd.tmpfiles.rules or [ ];
            # Every line that opens the database: sqlite3 on "$DB_PATH".
            sqlitePre = builtins.filter (l: lib.hasInfix "sqlite3" l && !(lib.hasPrefix "#" (lib.trim l))) (lib.splitString "\n" pre);
            syncScript = cfg.systemd.services.n8n-workflow-sync.script or "";
            adminScript = cfg.systemd.services.n8n-admin.script or "";
            sqliteAdmin = builtins.filter (l: lib.hasInfix "sqlite3" l && !(lib.hasPrefix "#" (lib.trim l))) (lib.splitString "\n" adminScript);
            sqliteSync = builtins.filter (l: lib.hasInfix "sqlite3" l && !(lib.hasPrefix "#" (lib.trim l)))
              (lib.splitString "\n" (cfg.systemd.services.n8n-workflow-sync.script or ""));
            checks = {
              stateDirMode = (sc.StateDirectoryMode or null) == "0700";
              umask = (sc.UMask or null) == "0077";
              # No tmpfiles z rule under the n8n-owned state dir: tmpfiles refuses the unsafe
              # path transition to a root-owned child, so the setup hands such children back.
              noTmpfilesInState = !(builtins.any (r: lib.hasInfix "/var/lib/n8n/" r) rules);
              # Root hands a root-owned managed directory back without following links:
              # find -P discovers it, -execdir chown -h changes it from inside its parent.
              rootHandback = lib.hasInfix "-type d -user root -execdir chown -h n8n:n8n {} +" pre;
              configModeAsN8n = lib.hasInfix "as_n8n chmod 0600 /var/lib/n8n/.n8n/config" pre;
              # Every command run as n8n goes through as_n8n, which closes the env writer's fd 3.
              fdClosedForN8n = lib.hasInfix ''runuser -u n8n -- "$@" 3>&-; }'' pre
                && builtins.length (lib.splitString "runuser" pre) == 2;
              # The credentials copy is removed before any step that can fail.
              credsRemovedFirst =
                let parts = lib.splitString ''rm -f "$SETUP_DIR/credentials.json"'' pre; in
                builtins.length parts > 1
                && !(lib.hasInfix "is not a directory" (builtins.head parts))
                && !(lib.hasInfix "sqlite3" (builtins.head parts)) && !(lib.hasInfix "/var/lib/n8n/.n8n" (builtins.head parts));
              # A fresh install: root creates only /var/lib/n8n, owned by n8n.
              coldBoot = lib.hasInfix "install -d -m 0700 -o n8n -g n8n /var/lib/n8n" pre;
              # A missing admin claims n8n's owner placeholder; nothing is inserted.
              # A fresh install completes n8n's own owner setup (which marks the owner set up);
              # nothing is inserted.
              adminClaimsPlaceholder = lib.hasInfix "/rest/owner/setup" adminScript && !(lib.hasInfix "INSERT INTO user" adminScript);
              # A failed admin step stops n8n.
              adminFailureStopsN8n = lib.hasInfix "systemctl stop --no-block n8n.service"
                (cfg.services.n8n-tailscale.adminFailedScript.text or "")
              && (cfg.systemd.services.n8n-admin.serviceConfig.ExecStopPost or "") == "${cfg.services.n8n-tailscale.adminFailedScript}";
              # A stop requested by systemd mid-run (Result=signal, status TERM) is not a failure;
              # any other result still stops n8n.
              adminStopCleanOnTerm = let t = cfg.services.n8n-tailscale.adminFailedScript.text or ""; in
                lib.hasInfix "[[ \"$SERVICE_RESULT\" == signal && \"\${EXIT_STATUS:-}\" == TERM ]]; then exit 0; fi" t
                && lib.hasInfix "[[ \"$SERVICE_RESULT\" == success ]]; then exit 0; fi" t;
              # Every admin sqlite3 call waits out a short write lock.
              adminSqliteTimeout = sqliteAdmin != [ ] && builtins.all (l: lib.hasInfix "-cmd '.timeout 15000'" l) sqliteAdmin;
              # The admin password is trimmed once, by the shared reader; owner setup and the
              # hash both use that value.
              adminPasswordTrimmedOnce =
                let reader = builtins.unsafeDiscardStringContext "${cfg.services.n8n-tailscale.readSecretScript}"; in
                lib.hasInfix "ADMIN_PASSWORD=$(${reader} " adminScript
                && !(lib.hasInfix ".strip()" adminScript)
                && lib.hasInfix "printf '%s' \"$ADMIN_PASSWORD\" | jq" adminScript
                && lib.hasInfix "ADMIN_HASH=$(printf '%s' \"$ADMIN_PASSWORD\" |" adminScript;
              # One deadline for every wait in the admin step, and a time limit on every request.
              adminOneDeadline =
                let curls = builtins.filter (l: lib.hasInfix "curl " l && !(lib.hasPrefix "#" (lib.trim l))) (lib.splitString "\n" adminScript); in
                lib.hasInfix "deadline=$((SECONDS + 270))" adminScript
                && !(lib.hasInfix "seq 1 30" adminScript) && !(lib.hasInfix "seq 1 90" adminScript)
                && curls != [ ] && builtins.all (l: lib.hasInfix "--max-time" l) curls;
              # Upgrade-path modes: .n8n and the database files are tightened on every start, as n8n.
              upgradeModes = lib.hasInfix "as_n8n chmod 0700 /var/lib/n8n/.n8n\n" pre
                && lib.hasInfix "as_n8n ${builtins.unsafeDiscardStringContext "${cfg.services.n8n-tailscale.tightenDbScript}"} /var/lib/n8n/.n8n" pre;
              # Sync refuses an empty key before exporting it.
              syncKeyGuard = lib.hasInfix "if [[ -z \"$N8N_ENCRYPTION_KEY\" ]]; then" syncScript
                && lib.hasInfix "export N8N_ENCRYPTION_KEY" syncScript;
              # The reader fails on an unreadable input and on an empty value.
              readerFailsClosed = let t = cfg.services.n8n-tailscale.readSecretScript.text or ""; in
                lib.hasInfix "set -euo pipefail" t && lib.hasInfix "if [[ -z \"$value\" ]]; then" t;
              # Sync's CLI keeps the service's privacy settings (it loads no env file).
              syncPrivacyEnv = let e = cfg.systemd.services.n8n-workflow-sync.environment or { }; in
                (e.N8N_DIAGNOSTICS_ENABLED or null) == "false" && (e.N8N_VERSION_NOTIFICATIONS_ENABLED or null) == "false";
              # Workflow sync takes the key from the key file, trimmed like the service's. The
              # VM test (untrimmed key fixture, sync must import) is the runtime check.
              syncKeyFromFile =
                let reader = builtins.unsafeDiscardStringContext "${cfg.services.n8n-tailscale.readSecretScript}"; in
                lib.hasInfix "N8N_ENCRYPTION_KEY=$(${reader} /run/secrets/n8n-encryption-key)" syncScript
                && lib.hasInfix "read_secret() { ${reader} \"$1\"; }" pre
                && !(lib.hasInfix "/run/n8n-setup/env" syncScript);
              # The setup runs as root under the same umask: every directory it makes is
              # created owned by n8n, parent before child, never by a bare mkdir -p.
              # The root setup never creates, chowns or writes inside the state directory as
              # root: directories are made by n8n itself (runuser), after refusing a symlink,
              # and the admin-password update runs as n8n too.
              handoffParentFirst = lib.hasInfix "as_n8n install -d -m 0700 /var/lib/n8n/.n8n /var/lib/n8n/.n8n/nodes" pre;
              dataDirsHandoff = lib.hasInfix ''as_n8n install -d -m 0700 "$dir"'' pre;
              refusesSymlinks = lib.hasInfix ''[[ -L "$p" ]]'' pre;
              noRootChownInstall = !(lib.hasInfix "install -d -o" pre);
              preRead = lib.hasInfix "ENV_FILE" pre;
              inherit preWired;
              noMkdir = !(lib.hasInfix "mkdir" pre);
              # The admin user is set after n8n starts (n8n-admin.service), as n8n.
              adminSqliteAsN8n = sqliteAdmin != [ ] && builtins.all (l: lib.hasInfix "as_n8n" l) sqliteAdmin
                && !(lib.hasInfix "sqlite3" pre);
              # The admin unit needs a successful setup and a running n8n.
              adminRequiresSetup = builtins.all (u: builtins.elem u (cfg.systemd.services.n8n-admin.requires or [ ]) && builtins.elem u (cfg.systemd.services.n8n-admin.after or [ ]))
                [ "n8n-setup.service" "n8n.service" ];
              # A missing or empty admin password file stops the setup, so n8n does not start.
              setupChecksAdminPassword = lib.hasInfix "Admin password file not found" pre && lib.hasInfix "Admin password file is empty" pre;
              adminUnit = (cfg.systemd.services.n8n-admin.serviceConfig.User or null) == "root"
                && builtins.elem "n8n.service" (cfg.systemd.services.n8n-admin.after or [ ])
                && builtins.elem "n8n.service" (cfg.systemd.services.n8n-admin.wantedBy or [ ]);
              # A change to the setup (n8n's env) restarts n8n.
              restartOnSetupChange = builtins.elem setup (cfg.systemd.services.n8n.restartTriggers or [ ]);
              # No sqlite3 call reads an rc file (n8n's home is its state dir), and the
              # root setup takes the admin count only as a plain number, never as arithmetic.
              noSqliteRc = sqliteSync != [ ] && builtins.all (l: lib.hasInfix "-init /dev/null" l) (sqliteAdmin ++ sqliteSync);
              adminCountChecked = lib.hasInfix ''[[ ! "$ADMIN_EXISTS" =~ ^[0-9]+$ ]]'' adminScript && !(lib.hasInfix ''"$ADMIN_EXISTS" -eq'' adminScript);
              # The workflow diagnostic is not installed by this module (it has its own PR).
              noDiagnostic = !(builtins.any (p: (p.name or "") == "n8n-diagnose-workflow") cfg.environment.systemPackages);
            };
            failed = builtins.attrNames (lib.filterAttrs (_: v: !v) checks);
          in
          if failed == [ ] then true
          else builtins.throw "FAIL: n8n state directory — failed checks (nixpkgs ${nixpkgsFor.lib.version}): ${builtins.toJSON failed}"
        )
        n8nNixpkgs;

    # The root setup is its own unit with nothing n8n writes in its environment; the env
    # file systemd loads for n8n, and the copied credentials, live in a root-owned
    # directory; no root unit loads that env file.
    n8n-runtime-env-root =
      # n8n runs on the Pi (vendor nixpkgs); choir's gated n8n uses the root one.
      builtins.all
        (nixpkgsFor:
          let
            inherit (nixpkgs) lib;
            mk = extra: evalConfig {
              inherit nixpkgsFor;
              modules = [
                ../modules/services/n8n.nix
                {
                  services.n8n-tailscale = {
                    enable = true;
                    encryptionKeyFile = "/run/secrets/n8n-encryption-key";
                    tailscaleServe.enable = false;
                    workflows = [ "/etc/n8n-test-workflow.json" ];
                    communityPackages = [ "n8n-nodes-example" ];
                    adminPasswordFile = "/run/secrets/n8n-admin-password";
                  } // extra;
                }
              ];
            };
            cfg = mk { credentialsFile = "/run/secrets/n8n-credentials.json"; };
            noCreds = mk { };
            svcs = cfg.systemd.services;
            envOf = u: lib.toList (svcs.${u}.serviceConfig.EnvironmentFile or [ ]);
            allEnvFiles = lib.concatMap (u: lib.toList (u.serviceConfig.EnvironmentFile or [ ])) (builtins.attrValues svcs);
            execs = u: lib.concatMap (k: map toString (lib.toList (svcs.${u}.serviceConfig.${k} or [ ])))
              [ "ExecStartPre" "ExecStart" "ExecStartPost" "ExecStop" "ExecStopPost" "ExecReload" ];
            elevated = u: builtins.any (e: lib.hasPrefix "+" e || lib.hasPrefix "!" e) (execs u);
            isRoot = u: (svcs.${u}.serviceConfig.User or "root") == "root";
            n8nUnits = builtins.filter (n: lib.hasPrefix "n8n" n) (builtins.attrNames svcs);
            setupText = s: s.services.n8n-tailscale.setupScript.text or "";
            st = svcs.n8n-setup.serviceConfig;
            checks = {
              n8nEnv = envOf "n8n" == [ "-/run/n8n-setup/env" ];
              noElevatedSteps = !(builtins.any elevated n8nUnits);
              rootUnitsLoadNoEnvFile = builtins.all (u: !(isRoot u) || envOf u == [ ]) n8nUnits;
              setupUnit = (st.Type or null) == "oneshot" && (st.User or null) == "root" && (st.UMask or null) == "0077"
                && (svcs.n8n-setup.environment.HOME or null) == "/root" && envOf "n8n-setup" == [ ]
                && !(st.RemainAfterExit or false);
              n8nRequiresSetup = builtins.elem "n8n-setup.service" (svcs.n8n.requires or [ ])
                && builtins.elem "n8n-setup.service" (svcs.n8n.after or [ ]);
              tmpfilesDir = builtins.elem "d /run/n8n-setup 0750 root n8n -" (cfg.systemd.tmpfiles.rules or [ ]);
              setupDirFirst = lib.hasInfix "install -d -m 0750 -o root -g n8n \"$SETUP_DIR\"" (setupText cfg);
              noServiceUserDir = builtins.all (f: !(lib.hasInfix "/run/n8n/" (toString f))) allEnvFiles;
              credsInstalled = lib.hasInfix "install -m 0640 -o root -g n8n" (setupText cfg);
              staleCredsRemoved = lib.hasInfix "rm -f \"$SETUP_DIR/credentials.json\"" (setupText noCreds);
            };
            failed = builtins.attrNames (lib.filterAttrs (_: v: !v) checks);
          in
          if failed == [ ] then true
          else builtins.throw "FAIL: n8n runtime env — failed checks (nixpkgs ${nixpkgsFor.lib.version}): ${builtins.toJSON failed}"
        )
        n8nNixpkgs;

    n8n-disabled = shouldEval "n8n: disabled" {
      modules = [
        ../modules/services/n8n.nix
        { services.n8n-tailscale.enable = false; }
      ];
    };

    # ── Open-WebUI ────────────────────────────────────────────────
    open-webui-minimal = shouldEval "open-webui: minimal config" {
      modules = [
        ../modules/services/open-webui.nix
        {
          services.open-webui-tailscale = {
            enable = true;
            secretKeyFile = "/run/secrets/webui-secret";
            tailscaleServe.enable = false;
          };
        }
      ];
    };

    # The secrets env that systemd loads into the root ExecStartPre (and the main
    # process), and that the helper units source, lives in a root-owned runtime
    # directory the service user can read but not write.
    open-webui-runtime-env-root =
      let
        inherit (nixpkgs) lib;
        cfg = evalConfig {
          modules = [
            ../modules/services/open-webui.nix
            {
              services.open-webui-tailscale = {
                enable = true;
                secretKeyFile = "/run/secrets/webui-secret";
                tailscaleServe.enable = false;
              };
            }
          ];
        };
        svcs = cfg.systemd.services;
        allEnvFiles = lib.concatMap (u: lib.toList (u.serviceConfig.EnvironmentFile or [ ])) (builtins.attrValues svcs);
        scripts = lib.concatMapStringsSep "\n" (u: u.script or "") (builtins.attrValues svcs);
        checks = {
          mainEnv = lib.toList (svcs.open-webui.serviceConfig.EnvironmentFile or [ ]) == [ "-/run/open-webui-setup/secrets.env" ];
          tmpfilesDir = builtins.elem "d /run/open-webui-setup 0750 root open-webui -" (cfg.systemd.tmpfiles.rules or [ ]);
          noServiceUserDir = builtins.all (f: !(lib.hasInfix "/run/open-webui/" (toString f))) allEnvFiles;
          helpersReadNewPath = !(lib.hasInfix "/run/open-webui/secrets.env" scripts);
        };
        failed = builtins.attrNames (lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then true
      else builtins.throw "FAIL: open-webui runtime env — failed checks: ${builtins.toJSON failed}";

    open-webui-missing-secret-key-rejected = shouldFail "open-webui: missing secret key rejected" {
      modules = [
        ../modules/services/open-webui.nix
        {
          services.open-webui-tailscale = {
            enable = true;
            tailscaleServe.enable = false;
            # secretKeyFile intentionally omitted — assertion should fire
          };
        }
      ];
    };

    open-webui-with-testing = shouldEval "open-webui: with testing enabled" {
      modules = [
        ../modules/services/open-webui.nix
        {
          services.open-webui-tailscale = {
            enable = true;
            tailscaleServe.enable = false;
            testing.enable = true;
            testing.apiKeyFile = "/run/secrets/e2e-key";
            secretKeyFile = "/run/secrets/webui-secret";
          };
        }
      ];
    };

    open-webui-testing-requires-secret-key = shouldFail "open-webui: testing without secretKeyFile" {
      modules = [
        ../modules/services/open-webui.nix
        {
          services.open-webui-tailscale = {
            enable = true;
            tailscaleServe.enable = false;
            testing.enable = true;
            testing.apiKeyFile = "/run/secrets/e2e-key";
            # secretKeyFile intentionally omitted — assertion should fire
          };
        }
      ];
    };

    open-webui-auto-memory-requires-memory = shouldFail "open-webui: autoMemory without memory" {
      modules = [
        ../modules/services/open-webui.nix
        {
          services.open-webui-tailscale = {
            enable = true;
            tailscaleServe.enable = false;
            autoMemory.enable = true;
            memory.enable = false;
          };
        }
      ];
    };

    open-webui-disabled = shouldEval "open-webui: disabled" {
      modules = [
        ../modules/services/open-webui.nix
        { services.open-webui-tailscale.enable = false; }
      ];
    };

    # ── UniFi MCP ─────────────────────────────────────────────────
    unifi-mcp-minimal = shouldEval "unifi-mcp: minimal config" {
      modules = [
        ../modules/services/unifi-mcp.nix
        {
          services.unifi-mcp = {
            enable = true;
            host = "192.168.1.1";
            passwordFile = "/run/secrets/unifi-password";
          };
        }
      ];
    };

    unifi-mcp-disabled = shouldEval "unifi-mcp: disabled" {
      modules = [
        ../modules/services/unifi-mcp.nix
        { services.unifi-mcp.enable = false; }
      ];
    };

    # ── Sancta Gallery: the tailnet bind must not race tailscaled ──
    #
    # The own-origin shape binds a Tailscale address, which tailscaled assigns
    # after it starts. `After=network.target` says nothing about that, so on
    # 2026-07-30 the deployed unit could bind() before the address existed, get
    # EADDRNOTAVAIL, burn Restart=always/startLimitBurst in ~25s and stay
    # permanently failed. Assert the ordering AND the probe on the real host
    # config, so the fix cannot be silently dropped by a later refactor.
    sancta-gallery-choir-waits-for-tailscaled =
      let
        svc = self.nixosConfigurations.sancta-choir.config.systemd.services.sancta-gallery;
        checks = {
          bindIsTailnet = nixpkgs.lib.hasPrefix "100." svc.environment.GALLERY_BIND;
          orderedAfterTailscaled = builtins.elem "tailscaled.service" svc.after;
          wantsTailscaled = builtins.elem "tailscaled.service" svc.wants;
          # Ordering alone is not enough: tailscaled can be active before the
          # address is assigned, so the unit must also wait on the bind itself.
          hasBindProbe = (svc.serviceConfig.ExecStartPre or null) != null;
          # The probe may spend 60s; the 90s systemd default would SIGTERM it.
          timeoutRaised = (svc.serviceConfig.TimeoutStartSec or 90) >= 120;

          # The rate-limit window must hold `startLimitBurst + 1` attempts, not
          # just `startLimitBurst`. systemd resets the window when
          # `begin + interval < now` (STRICT), and one attempt actually costs a
          # little MORE than the nominal `probe wait + RestartSec` (the probe's
          # deadline loop overshoots the last second, plus restart scheduling).
          # A window of exactly `burst * cost` therefore lets the (burst+1)-th
          # start land just past the boundary, where systemd RESETS the counter
          # instead of denying it — the count never reaches the burst, the unit
          # never enters `failed`, and OnFailure never fires: it retries forever,
          # silently. The first fix on #554 used `>= cost * burst` and was STILL
          # on the wrong side of that boundary; two reviewers flagged it. `+ 1`
          # attempt of headroom absorbs the overshoot. This assertion ties the
          # numbers together so the next edit to any one fails CI, not prod.
          startLimitWindowExhaustible =
            let
              attemptCost = 60 + svc.serviceConfig.RestartSec; # probe wait + backoff
            in
            svc.startLimitIntervalSec >= attemptCost * (svc.startLimitBurst + 1);
        };
        failed = builtins.filter (name: !checks.${name}) (builtins.attrNames checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir sancta-gallery would race tailscaled at boot — failed checks: ${builtins.toJSON failed}";

    # Negative control for the branch above: the loopback shape must NOT pull in
    # tailscaled or the probe. Without this, making the ordering unconditional
    # would pass the test above while adding a dangling dependency on every host
    # that uses the loopback shape — a check that cannot fail.
    sancta-gallery-loopback-has-no-tailscaled-dep =
      let
        config = evalConfig {
          modules = [
            ../modules/services/sancta-gallery.nix
            {
              services.sancta-gallery.enable = true;
              # bind defaults to 127.0.0.1 — the loopback shape.
              users.users.nixos = {
                isNormalUser = true;
                group = "users";
              };
            }
          ];
        };
        svc = config.systemd.services.sancta-gallery;
        leaked = builtins.elem "tailscaled.service" (svc.after ++ svc.wants);
        probed = (svc.serviceConfig.ExecStartPre or null) != null;
      in
      if !leaked && !probed then
        true
      else
        builtins.throw "FAIL: sancta-gallery loopback shape gained tailnet-only wiring (tailscaled dep: ${builtins.toJSON leaked}, bind probe: ${builtins.toJSON probed}) — the own-origin branch is not actually conditional.";

    # Verify the tailscale-dns-watchdog ships the same windowed crash-loop
    # breaker + operator alert (#450) on every host that imports the shared
    # tailscale module. Reads the rendered unit script — pure eval, no IFD.
    tailscale-dns-watchdog-breaker =
      let
        # sancta-claw, hermes-claw, zero-kuzea retired 2026-08-20 (destroyed
        # machines — see docs/retired.md); dropped from this list along with
        # them.
        hosts = [
          "rpi5"
          "rpi5-full"
          "sancta-choir"
        ];
        required = [
          "CRASH_LOOP_MAX"
          ''find "$RESTART_LOG_DIR" -maxdepth 1 -type f -mmin "-$CRASH_LOOP_WINDOW_MIN"''
          "NOT restarting"
          "Manual intervention needed"
          "exit 1"
        ];
        missingFor =
          host:
          let
            body = self.nixosConfigurations.${host}.config.systemd.services.tailscale-dns-watchdog.script;
          in
          builtins.filter (s: !(nixpkgs.lib.hasInfix s body)) required;
        failures = builtins.filter (h: missingFor h != [ ]) hosts;
        # rpi5-full must additionally wire the Telegram alert credentials.
        rpi5AlertWired =
          self.nixosConfigurations.rpi5-full.config.services.tailscale-dns-watchdog.telegramEnvFile != null;
      in
      if failures == [ ] && rpi5AlertWired then
        true
      else
        builtins.throw "FAIL: tailscale-dns-watchdog breaker — hosts missing sentinels: ${builtins.toJSON failures}; rpi5-full alert wired: ${builtins.toJSON rpi5AlertWired}";

    # hermes-claw-upstream-module, sancta-claw-smoke-test-zdr-checks: retired
    # 2026-08-20 with hermes-claw and sancta-claw respectively (see
    # docs/retired.md) — both read config off nixosConfigurations attributes
    # (hermes-claw, sancta-claw) that no longer exist.

    # ── sancta-statusline-refresh ─────────────────────────────────
    # The status bar renders a cached file and queries nothing itself, because
    # it runs on every prompt. This unit is the half that fills that file. On
    # 2026-08-01 only the renderer existed, so the bar showed a fifteen-hour-old
    # snapshot that looked perfectly current — six asks when there were fourteen.
    # Nothing was broken in a way any check could see; the renderer worked
    # correctly on stale input. These assertions pin the wiring that makes the
    # file get written at all.
    sancta-statusline-refresh-choir-wiring =
      let
        svc = self.nixosConfigurations.sancta-choir.config.systemd.services.sancta-statusline-refresh;
        timer = self.nixosConfigurations.sancta-choir.config.systemd.timers.sancta-statusline-refresh;
        soulRoot = toString self.nixosConfigurations.sancta-choir.config.services.sancta-soul-volume.mountPoint;
        # 2026-08-20: state.json moved into its own directory (index/statusline/)
        # so ReadWritePaths could target the DIRECTORY — atomic rename needs
        # directory-write, which a single-file entry cannot grant. See the
        # module's own comment on stateDir/ReadWritePaths for the reproduced
        # failure and why a directory holding exactly one file is still
        # least-privilege.
        stateDir = "${soulRoot}/index/statusline";
        stateFile = "${stateDir}/state.json";
        # 2026-08-21: the script's stale-probe opens index/orchestrator/queue.db
        # (WAL-mode sqlite) READ-ONLY via node:sqlite. A WAL reader still needs
        # write access to that database's `-shm` sidecar — SQLite's WAL reader
        # contract, not a script choice — so under ProtectSystem=strict the
        # open failed without this directory writable too, and the stale-probe
        # silently degraded to -1 ("⚠ stale ?") while the unit still exited 0.
        # See the module's own comment on orchestratorDir/ReadWritePaths for
        # the reproduced failure.
        orchestratorDir = "${soulRoot}/index/orchestrator";
        refreshScript = "${soulRoot}/index/bin/statusline-refresh";

        checks = {
          # Mount-gated: without the soul volume the state file's directory does
          # not exist, and a run would fail every fifteen minutes forever.
          mountGated = svc.unitConfig.ConditionPathIsMountPoint or null == soulRoot;
          requiresMount = builtins.elem "sancta-soul-mount.service" (svc.requires or [ ]);

          # Exactly TWO writable paths (changed 2026-08-21 — see orchestratorDir
          # above), each the narrowest directory one part of the script
          # structurally needs to touch:
          #
          # - the state DIRECTORY, not the state file (changed 2026-08-20): the
          #   refresher's atomic write is mktemp-a-sibling-then-mv, and
          #   rename(2) needs write on the containing directory, not just the
          #   file being replaced — a single-file ReadWritePaths entry cannot
          #   satisfy that (reproduced live: state dir chmod 555, refresher's
          #   mktemp fails, unit exits 1). Still least-privilege: `stateDir`
          #   holds exactly one file (state.json) and nothing else.
          # - the orchestrator DIRECTORY (added 2026-08-21): the stale-probe's
          #   WAL-mode read of queue.db needs write access to that db's `-shm`
          #   sidecar even though the open itself is read-only — without this
          #   entry the probe silently degrades to -1 instead of failing loudly.
          #
          # Both `-` prefixed (review finding, 2026-08-19, still applies to the
          # directory form): a bare path that does not exist yet fails the
          # ProtectSystem=strict bind-mount before the unit ever starts; `-` is
          # systemd's documented "ignore if absent" marker, not a widening —
          # these two directories are still the ONLY writable paths, and each
          # holds nothing but what the one part of the script it serves needs.
          onlyStateAndOrchestratorWritable =
            (svc.serviceConfig.ReadWritePaths or [ ]) == [
              "-${stateDir}/"
              "-${orchestratorDir}/"
            ];

          # Network is REQUIRED here, unlike the doctrine guard: the ask list
          # comes from GitHub. If this were ever narrowed to AF_UNIX the unit
          # would still start, still exit 0, and silently write an empty ask
          # list — which the bar renders as a clear queue.
          hasNetwork =
            builtins.elem "AF_INET" (svc.serviceConfig.RestrictAddressFamilies or [ ])
            && builtins.elem "AF_UNIX" (svc.serviceConfig.RestrictAddressFamilies or [ ]);

          # The cadence has to stay far below the twelve hours after which the
          # bar starts marking itself stale, or the number means "recently"
          # rather than "now".
          timerEvery15 = (timer.timerConfig.OnCalendar or "") == "*:0/15";

          # After a reboot the bar would otherwise render whatever the file held
          # when the machine went down, with no marker for twelve hours.
          catchesUp = (timer.timerConfig.Persistent or false) == true;

          # A run that outlives its own cadence stacks refreshes instead of
          # replacing them.
          boundedRun = (svc.serviceConfig.TimeoutStartSec or "") == "3m";

          # Single-source-of-logic (amended 2026-08-19): ExecStart must invoke
          # the INDEX repo's script directly — this module carries no refresh
          # logic of its own, only the clock and the contract.
          execIsIndexScript = (svc.serviceConfig.ExecStart or "") == refreshScript;

          # ExecStart is deliberately NOT a store path (see the module's "WORKS-
          # BY-LUCK TRAP" comment), so tests/unit-script-refs.nix cannot verify
          # it resolves. ExecStartPre must be the replacement guard: a real
          # existence+executable check on the exact script path.
          hasExistenceGuard = (svc.serviceConfig.ExecStartPre or "") == "${pkgs.coreutils}/bin/test -x ${refreshScript}";

          # The env contract: the three variables the INDEX script requires,
          # exactly as agreed — a drift here silently breaks the script even
          # though the unit itself stays green.
          hasEnvContract =
            let
              env = svc.serviceConfig.Environment or [ ];
            in
            builtins.elem "SANCTA_STATUSLINE_STATE=${stateFile}" env
            && builtins.elem "SANCTA_STATUSLINE_REPO=alexandru-savinov/nixos-config" env
            # sancta-wq-tick.service joined this list on 2026-08-22: the queue's
            # heartbeat reports trouble through the dead-letter, but only for
            # failures that happen INSIDE a tick — a unit that dies before any
            # queue bookkeeping (missing script, node import failure, a
            # ReadWritePaths bind-mount that won't start) writes nothing at all
            # and would stop as silently as the stall this repo just fixed.
            # sancta-archive-deadman.service joined on 2026-08-23: the
            # mount-independent dead-man for the transcript archive. Its red
            # state must reach the status bar in the mounted-but-heartbeat-
            # stale case; in the mount-absent case this refresher itself may
            # be silent, and systemctl --failed + the journal stay the alarm.
            # sancta-absent-guard.service joined on 2026-09-26: the clock for
            # the house's absence guard. The bar's own violation count comes
            # from `absent-guard --count`, so is-failed on this unit is what
            # says whether that number is being produced at all.
            # auditd and crowdsec joined on
            # 2026-10-31 (modules/services/soc-in-a-box.nix): long-running
            # units, and crowdsec needs the hub at every start, so a failed
            # start must reach the bar rather than only the journal.
            # audit-rules-nixos.service joined on 2026-11-02: auditd can be
            # active with no rules loaded, and only this oneshot's failed
            # state says so.
            # vulnix.service joined on 2026-11-10: a failed nightly scan keeps
            # the previous report, so only its failed state says the scanner
            # stopped.
            # soc-alarm-audit / soc-alarm-bans joined on 2026-11-10: the
            # oneshots behind vigil's soc-audit / soc-bans contracts.
            # sancta-soc-page.service joined on 2026-11-10: the SOC page's
            # daily rebuild. A red rebuild must reach the bar, not only the
            # journal, or the gallery serves a stale reading in silence.
            && (svc.environment.SANCTA_STATUSLINE_UNITS or "") == "sancta-gallery.service sancta-doctrine-guard.service sancta-soul-mirror.timer sancta-wq-tick.service sancta-archive-deadman.service sancta-absent-guard.service auditd.service crowdsec.service audit-rules-nixos.service vulnix.service soc-alarm-audit.service soc-alarm-bans.service sancta-soc-page.service";

          # The units value has spaces, so the RENDERED unit must quote it:
          # unquoted, systemd keeps only the first unit (live on choir until
          # 2026-11-11, the bar watched sancta-gallery alone).
          unitsQuotedInUnit =
            nixpkgs.lib.hasInfix ''Environment="SANCTA_STATUSLINE_UNITS=''
              self.nixosConfigurations.sancta-choir.config.systemd.units."sancta-statusline-refresh.service".text;
        };

        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir statusline-refresh wiring — failed checks: ${builtins.toJSON failed}";

    # soc-in-a-box is detection only (owner decision 2026-11-01): CrowdSec
    # records decisions but nothing applies them to the firewall. Banning is a
    # later, council-gated step (Vigil horizon, phase 4), so a bouncer unit
    # appearing on choir must fail here rather than start enforcing silently.
    soc-in-a-box-choir-no-firewall-bouncer =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
      in
      if cfg.services.crowdsec.enable && !(cfg.systemd.services ? crowdsec-firewall-bouncer)
      then true
      else builtins.throw "FAIL: sancta-choir has a crowdsec-firewall-bouncer unit (or crowdsec is off); bans wait for a council-gated step";

    sancta-choir-firewall-ports =
      let
        firewall = self.nixosConfigurations.sancta-choir.config.networking.firewall;
        actual = {
          inherit (firewall) allowedTCPPorts allowedTCPPortRanges allowedUDPPorts allowedUDPPortRanges interfaces;
        };
        # origin/main (ed7bed8): OpenSSH and CrowdSec opt out. Tailscale
        # opens UDP 41641, and no module adds per-interface port rules.
        expected = {
          allowedTCPPorts = [ ];
          allowedTCPPortRanges = [ ];
          allowedUDPPorts = [ 41641 ];
          allowedUDPPortRanges = [ ];
          interfaces = { };
        };
      in
      if actual == expected
      then true
      else builtins.throw "FAIL: sancta-choir firewall ports: expected ${builtins.toJSON expected}, got ${builtins.toJSON actual}";

    # Disk-pressure policy on sancta-choir: generation-count GC (not nix.gc),
    # min/max-free, weekly optimise, journald caps, auditd margin.
    choir-disk-policy =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        svc = cfg.systemd.services.choir-store-gc;
        gib = n: n * 1024 * 1024 * 1024;
        checks = {
          timerExists = cfg.systemd.timers ? choir-store-gc;
          timerDaily0230 = (cfg.systemd.timers.choir-store-gc.timerConfig.OnCalendar or "") == "*-*-* 02:30:00";
          deadmanCondition = (svc.unitConfig.ConditionPathExists or "") == "!/run/deploy-deadman-armed";
          keepsTen = cfg.choirStoreGc.keepGenerations == 10;
          scriptKeepsTen = nixpkgs.lib.hasInfix "export KEEP=10\n" cfg.choirStoreGc.scriptText;
          scriptProtectsBooted = nixpkgs.lib.hasInfix "/run/booted-system" cfg.choirStoreGc.scriptText
            && nixpkgs.lib.hasInfix "--delete-generations $del" cfg.choirStoreGc.scriptText
            && !(nixpkgs.lib.hasInfix "+$KEEP" cfg.choirStoreGc.scriptText);
          execIsGcScript = nixpkgs.lib.hasSuffix "-choir-store-gc" (toString svc.serviceConfig.ExecStart);
          scriptCollects = nixpkgs.lib.hasInfix "\n$NIX_GC\n" cfg.choirStoreGc.scriptText;
          gcAutomaticOff = cfg.nix.gc.automatic == false;
          minFree = cfg.nix.settings.min-free == gib 5;
          maxFree = cfg.nix.settings.max-free == gib 15;
          optimiseOn = cfg.nix.optimise.automatic == true;
          journaldMax = cfg.services.journald.settings.Journal.SystemMaxUse == "2G";
          journaldFree = cfg.services.journald.settings.Journal.SystemKeepFree == "4G";
          auditSpaceLeft = cfg.security.auditd.settings.space_left == 4096;
          auditSpaceLeftAction = cfg.security.auditd.settings.space_left_action == "syslog";
          auditAdminSuspend = cfg.security.auditd.settings.admin_space_left_action == "suspend";
        };
        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then true
      else builtins.throw "FAIL: sancta-choir disk policy — failed checks: ${builtins.toJSON failed}";

    # Journal size on the Pi: enough for about two weeks of logs, and free
    # space is always kept.
    rpi5-journal-size =
      let
        wrong = builtins.filter
          (host:
            let lines = nixpkgs.lib.splitString "\n" self.nixosConfigurations.${host}.config.services.journald.extraConfig; in
              !(builtins.all (l: builtins.elem l lines) [ "SystemMaxUse=2G" "SystemKeepFree=4G" "RuntimeMaxUse=50M" ]))
          [ "rpi5" "rpi5-full" ];
      in
      if wrong == [ ] then true
      else builtins.throw "FAIL: journal size limits are wrong on: ${builtins.toJSON wrong}";

    # /tmp policy on sancta-choir: the session-aware reaper ships in dry-run
    # mode, runs on its own timer, and /tmp/claude-* is exempt from file aging.
    choir-tmp-reaper =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        checks = {
          timerExists = cfg.systemd.timers ? choir-tmp-session-reaper;
          timerDaily0145 = (cfg.systemd.timers.choir-tmp-session-reaper.timerConfig.OnCalendar or "") == "*-*-* 01:45:00";
          dryRunDefault = cfg.choirTmpReaper.dryRun == true;
          excludesSession = cfg.choirTmpReaper.excludeSessions == [ "666bcb25" ];
          excludePassed = nixpkgs.lib.hasInfix "export EXCLUDE_SESSIONS=666bcb25\n" cfg.choirTmpReaper.scriptText;
          noRmRf = !(nixpkgs.lib.hasInfix "rm -rf" cfg.choirTmpReaper.scriptText);
          deletesWithFind = nixpkgs.lib.hasInfix "-xdev -delete" cfg.choirTmpReaper.scriptText;
          scriptDry = nixpkgs.lib.hasInfix "export DRY_RUN=1\n" cfg.choirTmpReaper.scriptText;
          noRootDelete = nixpkgs.lib.hasInfix "setpriv --reuid" cfg.choirTmpReaper.scriptText;
          # While dry-run, stock /tmp aging stays in force for claude trees;
          # the exemption comes only with an armed reaper.
          # The script resolves homes and groups with getent; it is glibc's own
          # `getent` output, not part of glibc.bin (the first live dry-run
          # logged "getent: command not found" and could never reap).
          getentOnPath = nixpkgs.lib.hasInfix (builtins.unsafeDiscardStringContext "${self.nixosConfigurations.sancta-choir.pkgs.getent}/bin") (builtins.unsafeDiscardStringContext cfg.choirTmpReaper.scriptText);
          agingExemptOnlyWhenArmed = !(builtins.elem "x /tmp/claude-*" cfg.systemd.tmpfiles.rules)
            && builtins.elem "x /tmp/claude-*"
            (self.nixosConfigurations.sancta-choir.extendModules {
              modules = [{ choirTmpReaper.dryRun = false; }];
            }).config.systemd.tmpfiles.rules;
        };
        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then true
      else builtins.throw "FAIL: sancta-choir tmp reaper — failed checks: ${builtins.toJSON failed}";

    # vulnix nightly (modules/services/vulnix-nightly.nix, SOC layer 2). The
    # SOC page asks `systemctl is-active vulnix.timer`, so the unit names are
    # a contract; the report must stay group-only (sancta reads it through
    # the vulnix group, nobody else can); and the scan runs under a hard
    # memory cap and a dedicated non-root user.
    vulnix-nightly-choir-shape =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        svc = cfg.systemd.services.vulnix or { };
        sc = svc.serviceConfig or { };
        timer = cfg.systemd.timers.vulnix or { };
        tc = timer.timerConfig or { };
        checks = {
          timerExists = cfg.systemd.timers ? vulnix;
          timerWanted = builtins.elem "timers.target" (timer.wantedBy or [ ]);
          timerPersistent = (tc.Persistent or false) == true;
          oneshot = (sc.Type or null) == "oneshot";
          dedicatedUser = (sc.User or null) == "vulnix" && (sc.DynamicUser or false) == false;
          stateDir = (sc.StateDirectory or null) == "vulnix" && (sc.StateDirectoryMode or null) == "0750";
          umask = (sc.UMask or null) == "0027";
          strict = (sc.ProtectSystem or null) == "strict" && (sc.ProtectHome or false) == true;
          noNewPrivs = (sc.NoNewPrivileges or false) == true;
          memoryCapped = (sc.MemoryMax or null) != null;
          sanctaReads = builtins.elem "vulnix" (cfg.users.users.sancta.extraGroups or [ ]);
        };
        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: ok: !ok) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir vulnix nightly shape — failed checks: ${builtins.toJSON failed}";

    # The kernel audit queue must not drop records under bursts: no rate
    # limit, and a backlog large enough for build/deploy bursts.
    soc-in-a-box-audit-limits =
      let
        a = self.nixosConfigurations.sancta-choir.config.security.audit;
      in
      if a.rateLimit == 0 && a.backlogLimit >= 32768 && a.failureMode == "printk"
      then true
      else builtins.throw "FAIL: sancta-choir audit limits: rateLimit=${toString a.rateLimit} backlogLimit=${toString a.backlogLimit} failureMode=${a.failureMode}";
    # root-exec uses one definition of a login session: auid is set. A uid
    # floor on auid would quietly narrow which logins the rule records.
    soc-in-a-box-root-exec-login-filter =
      let
        rules = self.nixosConfigurations.sancta-choir.config.security.audit.rules;
        rootExec = builtins.filter (nixpkgs.lib.hasInfix "-k root-exec") rules;
        ok = r: nixpkgs.lib.hasInfix "-F auid!=unset" r && !(nixpkgs.lib.hasInfix "-F auid>" r) && !(nixpkgs.lib.hasInfix "-F auid<" r);
      in
      if builtins.length rootExec == 2 && builtins.all ok rootExec
      then true
      else builtins.throw "FAIL: sancta-choir root-exec audit rules must filter on auid!=unset only: ${builtins.toJSON rootExec}";

    # sancta-choir records its flake revision, so a deployed generation can be
    # traced to a commit (nixos-version --configuration-revision, GC log).
    sancta-choir-configuration-revision =
      let rev = self.nixosConfigurations.sancta-choir.config.system.configurationRevision;
      in
      if rev != null && rev == (self.rev or self.dirtyRev or null) then true
      else builtins.throw "FAIL: sancta-choir configurationRevision is ${builtins.toJSON rev}";

    # An empty `units` list makes a host with dead services render identically
    # to a healthy one: the bar's "down" field can never populate. That is the
    # exact silent-pass this module family exists to prevent, so it must fail at
    # build time rather than ship a bar that cannot report.
    sancta-statusline-refresh-empty-units-rejected =
      shouldFail "statusline-refresh: empty units list rejected"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-statusline-refresh.nix
            {
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-statusline-refresh = {
                enable = true;
                units = [ ];
              };
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # ── sancta-wq-tick ────────────────────────────────────────────
    # The work queue's handlers are what keep the rest of the substrate honest
    # — soul-mirror health, MEMORY.md parity, witness requests rotting past
    # seven days, ExecStart contract drift. Until 2026-08-22 the only thing that
    # ran them was a live session happening to call bin/wq-tick, which is a
    # coincidence rather than a clock. It failed the way coincidences fail: on
    # 2026-08-21 and again on 2026-08-22 the status bar's `stale` counter read 7
    # — seven overdue tasks, twice — with nothing anywhere reporting that the
    # beat itself had stopped. These assertions pin the wiring that makes the
    # beat happen at all, and the two properties that decide whether it recovers
    # on its own: Persistent (a missed beat catches up) and a writable set that
    # actually covers what the handlers write (a false-narrow list fails at 3am,
    # not here).
    sancta-wq-tick-choir-wiring =
      let
        svc = self.nixosConfigurations.sancta-choir.config.systemd.services.sancta-wq-tick;
        timer = self.nixosConfigurations.sancta-choir.config.systemd.timers.sancta-wq-tick;
        soulRoot = toString self.nixosConfigurations.sancta-choir.config.services.sancta-soul-volume.mountPoint;
        indexRoot = "${soulRoot}/index";
        tickScript = "${indexRoot}/bin/wq-tick";
        orchestratorDir = "${indexRoot}/orchestrator";
        statuslineDir = "${indexRoot}/statusline";
        configRepo = "/var/lib/sancta/repos/nixos-config";

        checks = {
          # Without the soul volume there is no queue database, no tick script
          # and no handlers — a beat every half hour that can only fail.
          mountGated = svc.unitConfig.ConditionPathIsMountPoint or null == soulRoot;
          requiresMount = builtins.elem "sancta-soul-mount.service" (svc.requires or [ ]);

          # THE WAL × SANDBOX RELATION, which is where this class of bug lives.
          # Directories where a handler creates/renames siblings: bin/wq-tick
          # writes queue.db through SQLite in WAL mode (which creates and
          # renames -wal and -shm siblings, plus the flock file), and the
          # statusline-refresh handler writes its state through
          # mktemp-a-sibling-then-rename. rename(2) and sibling-creation both
          # need write on the CONTAINING DIRECTORY — a file-granular entry
          # cannot satisfy either, which this repo already reproduced live on
          # 2026-08-20 for the statusline unit.
          # FILE entries where the handler writes one inode in place, no
          # rename (2026-08-23 review finding — both were missing, so the
          # register series was measured-then-dropped every beat and the
          # weekly orphan-check dead-lettered on bin/harta's EROFS):
          # register-history.jsonl (appendFileSync) and HARTA.md
          # (writeFileSync, O_TRUNC on the bound inode).
          # Asserted as exact list equality so that WIDENING it (to all of
          # index/, say) is also a failing change and has to be argued for,
          # not just typed.
          writablePathsExact =
            (svc.serviceConfig.ReadWritePaths or [ ]) == [
              "-${orchestratorDir}/"
              "-${statuslineDir}/"
              "-${configRepo}/.git/"
              "-${indexRoot}/register-history.jsonl"
              "-${indexRoot}/HARTA.md"
              # 2026-09-26: the Jev calibration journal, argued in the module
              # next to the grant (append-only writer, file-granular).
              "-${indexRoot}/council/jev-journal.jsonl"
            ];

          # Network is REQUIRED, un-narrowed: the freshness handler curls the
          # gallery over the tailnet and the membrane on loopback, the
          # statusline handler talks to GitHub through gh, and the contract-drift
          # handler fetches over https. Narrowed to AF_UNIX this unit would
          # still start and still exit 0 — every network probe would just report
          # a dead surface forever.
          hasNetwork =
            builtins.elem "AF_INET" (svc.serviceConfig.RestrictAddressFamilies or [ ])
            && builtins.elem "AF_INET6" (svc.serviceConfig.RestrictAddressFamilies or [ ])
            && builtins.elem "AF_UNIX" (svc.serviceConfig.RestrictAddressFamilies or [ ]);

          timerEvery30 = (timer.timerConfig.OnCalendar or "") == "*:0/30";

          # The incident this whole unit answers. Without Persistent, a host
          # that was down — or a beat that was simply missed — resumes at the
          # next half hour with the overdue tasks still overdue and nothing
          # saying so, which is precisely the silent stall of 2026-08-21/22.
          catchesUp = (timer.timerConfig.Persistent or false) == true;

          # One tick claims at most three tasks at 60s each; five minutes leaves
          # headroom and stays far under the thirty-minute cadence, so a slow
          # beat cannot stack on the next one.
          boundedRun = (svc.serviceConfig.TimeoutStartSec or "") == "5m";

          # CONCURRENCY. Two properties in one string, both load-bearing:
          # `--nonblock` (never queue behind a running beat) and
          # `--conflict-exit-code 0` (a skipped beat is the system working, not
          # a failure — a unit that goes red every time it is busy trains its
          # reader to ignore it).
          execIsFlockWrappedScript =
            (svc.serviceConfig.ExecStart or "")
            == "${pkgs.util-linux}/bin/flock --nonblock --conflict-exit-code 0 ${orchestratorDir}/wq-tick.lock ${tickScript}";

          # ExecStart is deliberately NOT a store path (the script lives on the
          # soul volume), so tests/unit-script-refs.nix is blind to it. This is
          # the replacement guard, same as sancta-statusline-refresh's.
          hasExistenceGuard = (svc.serviceConfig.ExecStartPre or "") == "${pkgs.coreutils}/bin/test -x ${tickScript}";

          # bin/wq-tick exits 3 on orchestrator/STOP — a deliberate halt, not an
          # error. Without this the STOP file would paint the unit failed every
          # half hour, and the bar would report a broken clock while the clock
          # was obeying an instruction.
          stopIsNotFailure = (svc.serviceConfig.SuccessExitStatus or "") == "3";

          # queue.mjs derives the database path from $HOME. systemd gives a
          # service none by default, and queue.mjs's own fallback happens to be
          # right on this host — right by luck is not a thing to ship.
          hasHomeContract = builtins.elem "HOME=${builtins.dirOf soulRoot}" (svc.serviceConfig.Environment or [ ]);

          # THE HEARTBEAT IS ITSELF WATCHED. A tick that fails INSIDE a handler
          # lands in the queue's dead-letter, which the bar already renders. A
          # unit that dies BEFORE any queue bookkeeping — script missing, node
          # import failure, a bind-mount that stops the unit from starting —
          # writes nothing anywhere, and without this the heartbeat would go
          # silent exactly the way the stall it fixes did. Asserted here, in the
          # wq-tick block rather than only in the statusline one, so that
          # dropping the unit from that list fails as a wq-tick regression.
          selfIsWatched =
            builtins.elem "sancta-wq-tick.service"
              self.nixosConfigurations.sancta-choir.config.services.sancta-statusline-refresh.units;

          # THE PATH CONTRACT, at the input end. bin/wq-tick is a dispatcher:
          # the handler scripts it invokes by absolute path run as children of
          # THIS unit and resolve their own commands through THIS PATH, so a
          # missing package here breaks the queue at 3am and nothing at build
          # time. What each one supplies is enumerated in the module and checked
          # against the rendered PATH= by tests/execstart-path-contract.nix;
          # this assertion pins that they are wired in the first place.
          pathHasContract =
            let
              p = svc.path or [ ];
              has = pkg: builtins.elem pkg p;
            in
            builtins.all has [
              pkgs.nodejs
              pkgs.bash
              pkgs.curl
              pkgs.systemd
              pkgs.git
              pkgs.gh
              pkgs.jq
              pkgs.gnugrep
              pkgs.procps
              pkgs.coreutils
            ];
        };

        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir wq-tick wiring — failed checks: ${builtins.toJSON failed}";

    # Negative arm 1: the queue database, the tick script and every handler live
    # on the soul volume. Enabled without it, the unit would be a timer that can
    # only fail — and would fail from inside a sandbox whose ReadWritePaths point
    # at directories that do not exist, i.e. opaquely, at the systemd layer,
    # every half hour. Refuse at build time instead.
    sancta-wq-tick-without-soul-volume-rejected =
      shouldFail "wq-tick: requires the soul volume"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-wq-tick.nix
            {
              services.sancta-soul-volume.enable = false;
              services.sancta-wq-tick.enable = true;
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # Negative arm 2 — the one that proves the nodejs assertion can actually
    # LOSE. orchestrator/queue.mjs imports `node:sqlite`, which does not exist
    # before Node 22: on an older nodejs this unit evaluates, builds, activates,
    # and then dies at the first import every half hour on a host nobody is
    # watching. The version is faked by overlay rather than by pinning a real
    # old nodejs so the arm costs one eval and no download — `//` keeps the
    # derivation's outPath, so `path = [ nodejs ]` still renders and the ONLY
    # thing that changes is the fact the assertion reads.
    sancta-wq-tick-old-nodejs-rejected =
      shouldFail "wq-tick: rejects nodejs older than 22 (node:sqlite)"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-wq-tick.nix
            {
              nixpkgs.overlays = [ (_final: prev: { nodejs = prev.nodejs // { version = "20.19.0"; }; }) ];
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-wq-tick.enable = true;
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # Negative arm 3 — the range the FIRST version of this assertion let
    # through (review finding, 2026-08-22). node:sqlite exists on 22.12, so an
    # assertion written as `versionAtLeast "22"` passes there; queue.mjs passes
    # no --experimental-sqlite, and on 22.12 the module is still behind that
    # flag, so the unit would activate and then die at the first import every
    # half hour. A negative arm that only tries Node 20 cannot see this — it is
    # the permitted-but-broken middle, which is where a version floor is
    # actually wrong or right.
    sancta-wq-tick-flagged-nodejs-rejected =
      shouldFail "wq-tick: rejects nodejs 22.12 (node:sqlite still behind a flag)"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-wq-tick.nix
            {
              nixpkgs.overlays = [ (_final: prev: { nodejs = prev.nodejs // { version = "22.12.0"; }; }) ];
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-wq-tick.enable = true;
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # ── sancta-transcript-archive ─────────────────────────────────
    # The verbatim transcript (530 MB, ~0.5 GB/month) lives on ONE volume and
    # the weekly mirror tar excludes it by design, so until this unit it had no
    # second copy anywhere. These assertions pin the wiring that decides whether
    # the archive is (a) produced at all, (b) actually carried to rpi5, and
    # (c) unable to leak in clear or to damage the source — the three ways this
    # can be quietly wrong while every unit still reports green.
    sancta-transcript-archive-choir-wiring =
      let
        choir = self.nixosConfigurations.sancta-choir.config;
        svc = choir.systemd.services.sancta-transcript-archive;
        timer = choir.systemd.timers.sancta-transcript-archive;
        soulRoot = toString choir.services.sancta-soul-volume.mountPoint;
        archiveScript = "${soulRoot}/index/bin/transcript-archive";
        sourceDir = "${soulRoot}/projects";
        localDir = choir.services.sancta-soul-mirror.localDir;
        publishedDir = "${localDir}/soul-archive";
        stateDir = "/var/lib/sancta/transcript-archive";
        env = svc.serviceConfig.Environment or [ ];

        checks = {
          # Without the mount, the underlay directory is empty: a scan finds no
          # transcripts, and but for the producer's own empty-source guard the
          # run would exit 0 "healthy" while the guard read the same emptiness
          # and confirmed it. `requires` alone does not close this — a
          # ConditionPathExists-skipped mount still satisfies Requires=.
          mountGated = svc.unitConfig.ConditionPathIsMountPoint or null == soulRoot;
          requiresMount = builtins.elem "sancta-soul-mount.service" (svc.requires or [ ]);

          # THE TRANSPORT FACT. The objects reach rpi5 only because they sit
          # under the mirror's localDir: the forced command is
          # `rrsync -ro <localDir>` and the puller asks for remoteDir = "/".
          # Move them one directory up or sideways and the archive still looks
          # perfect on this host while no second copy exists anywhere.
          publishedUnderMirror =
            (choir.services.sancta-transcript-archive.publishedDir) == publishedDir
            && nixpkgs.lib.hasPrefix "${localDir}/" "${publishedDir}/";

          # THE ZERO-KNOWLEDGE FACT, the same relation read the other way. The
          # canonical manifest, the heartbeat and INDEX.md are plaintext
          # metadata (project names, session ids, sizes, a timeline); rpi5
          # pulls EVERYTHING under localDir, so they must live outside it.
          stateOutsidePublished =
            (choir.services.sancta-transcript-archive.stateDir) == stateDir
            && !(nixpkgs.lib.hasPrefix "${localDir}/" "${stateDir}/");

          # Exactly the two archive directories, as directories (rename(2)
          # needs write on the CONTAINING directory — reproduced live in this
          # repo on 2026-08-20) and `-` prefixed (a bare path that does not
          # exist yet fails the ProtectSystem=strict bind-mount before the unit
          # can produce its own honest error). Exact list equality so that
          # WIDENING it is a failing change that has to be argued for.
          writablePathsExact =
            (svc.serviceConfig.ReadWritePaths or [ ]) == [
              "-${publishedDir}/"
              "-${stateDir}/"
            ];

          # "NEVER delete, move or rewrite a source transcript" as a property of
          # the SANDBOX, not a promise in a script: ProtectSystem=strict makes
          # everything read-only except ReadWritePaths, and the source tree is
          # under neither entry. This is the falsifiable form of the module's
          # deliberate choice not to write a redundant ReadOnlyPaths line.
          sourceNotWritable =
            (svc.serviceConfig.ProtectSystem or "") == "strict"
            && !(builtins.any
              (p: nixpkgs.lib.hasPrefix (nixpkgs.lib.removePrefix "-" p) "${sourceDir}/")
              (svc.serviceConfig.ReadWritePaths or [ ]));

          # NO NETWORK. This producer reads local files, encrypts to public keys
          # and writes local files; rpi5 dials IN for the transport. Anything
          # that tried to send a transcript anywhere fails at the socket.
          noNetwork = (svc.serviceConfig.RestrictAddressFamilies or [ ]) == [ "AF_UNIX" ];

          # DAILY. The guard alarms when the heartbeat is older than two days,
          # which only leaves room for one missed beat if the cadence is daily —
          # the weekly shape borrowed from the mirror would tolerate a week of
          # silence before anything noticed.
          timerDaily = (timer.timerConfig.OnCalendar or "") == "*-*-* 04:20:00";

          # A missed beat otherwise waits a full day, and the two-day heartbeat
          # threshold turns one missed beat into an alarm.
          catchesUp = (timer.timerConfig.Persistent or false) == true;

          # CONCURRENCY, both properties load-bearing: `--nonblock` (never queue
          # behind a running run) and `--conflict-exit-code 0` (a beat skipped
          # while a hand-run is in flight is the system working, not a failure).
          execIsFlockWrappedScript =
            (svc.serviceConfig.ExecStart or "")
            == "${pkgs.util-linux}/bin/flock --nonblock --conflict-exit-code 0 ${stateDir}/transcript-archive.lock ${archiveScript}";

          # ExecStart is deliberately NOT a store path (the script lives on the
          # soul volume in the INDEX repo), so tests/unit-script-refs.nix is
          # blind to it. Same replacement guard as the other two soul units.
          hasExistenceGuard = (svc.serviceConfig.ExecStartPre or "") == "${pkgs.coreutils}/bin/test -x ${archiveScript}";

          # THE ENV CONTRACT the INDEX script reads. A drift here breaks the
          # script while the unit itself stays green — except for the source
          # path, where a wrong value means scanning an empty directory, which
          # the producer treats as an error rather than a clean run.
          hasEnvContract =
            builtins.elem "SANCTA_ARCHIVE_SOURCE=${sourceDir}" env
            && builtins.elem "SANCTA_ARCHIVE_PUBLISHED=${publishedDir}" env
            && builtins.elem "SANCTA_ARCHIVE_STATE=${stateDir}" env
            # CLOSED_AFTER is double-duty: the producer's live-file rule AND
            # the archive-check guard's missing-session threshold (the guard
            # reads the same variable and adds 24h of margin). If you retune
            # closedAfterSec, update this pin too — the guard follows the
            # value automatically; this string is the only thing that drifts.
            && builtins.elem "SANCTA_ARCHIVE_CLOSED_AFTER=172800" env;

          # RECIPIENTS AS A FILE, and it is the mirror's list verbatim.
          # A recipient can contain a SPACE — the mirror's second recipient is
          # an `ssh-ed25519 AAAA…` pubkey — so the space-separated env form
          # cannot represent the real list at all (reproduced 2026-08-23:
          # `age: error: malformed SSH recipient: "ssh-ed25519"`). This asserts
          # both halves: the file form is what the unit passes, and its
          # CONTENTS are exactly the mirror's recipients, one per line.
          recipientsFileIsMirrorList =
            let
              prefix = "SANCTA_ARCHIVE_RECIPIENTS_FILE=";
              entry = nixpkgs.lib.findFirst (e: nixpkgs.lib.hasPrefix prefix e) null env;
              file = if entry == null then null else nixpkgs.lib.removePrefix prefix entry;
              mirrorRecipients = choir.services.sancta-soul-mirror.recipients;
            in
            file != null
            && builtins.readFile file == nixpkgs.lib.concatStringsSep "\n" mirrorRecipients + "\n"
            && builtins.length mirrorRecipients >= 2;

          # A daily unit that touches no network can afford a loud failure path,
          # unlike the 15-minute statusline refresher. Its failure means the
          # second copy silently stopped being made.
          alertsOnFailure = builtins.elem "sancta-soul-mirror-alert@%N.service" (svc.onFailure or [ ]);

          # THE PATH CONTRACT at the input end — `bash` first and not optional,
          # since the script's `#!/usr/bin/env bash` shebang resolves the
          # INTERPRETER through this PATH. What each package supplies is checked
          # against the rendered PATH= by tests/execstart-path-contract.nix;
          # this pins that they are wired at all.
          pathHasContract =
            let
              p = svc.path or [ ];
            in
            builtins.all (pkg: builtins.elem pkg p) [
              pkgs.bash
              pkgs.age
              pkgs.jq
              pkgs.coreutils
              pkgs.findutils
            ];

          # Both directories exist, 0700, owned by the archiving user, before
          # the first beat: under ProtectSystem=strict the mirror's localDir is
          # read-only to this unit, so a first run on a fresh host could not
          # create the published subdirectory itself.
          tmpfilesCreateBothDirs =
            let
              rules = choir.systemd.tmpfiles.rules or [ ];
            in
            builtins.elem "d ${stateDir} 0700 sancta - -" rules
            && builtins.elem "d ${publishedDir} 0700 sancta - -" rules;
        };

        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir transcript-archive wiring — failed checks: ${builtins.toJSON failed}";

    # vigil watches sancta-doctrine-guard through a stamp the guard writes
    # itself, so that watching it grants vigil NO command execution. The
    # design only holds as a RELATION between two files (the module's stamp
    # path and the TOML contract's tinta) plus two absences (no cmdAllow, no
    # pre-created stamp). Each is pinned here, because each can break while
    # every unit still evaluates and vigil still reports something.
    sancta-doctrine-guard-choir-vigil-stamp =
      let
        choir = self.nixosConfigurations.sancta-choir.config;
        guard = choir.services.sancta-doctrine-guard;
        svc = choir.systemd.services.sancta-doctrine-guard;
        soulRoot = toString choir.services.sancta-soul-volume.mountPoint;
        schema = import ../modules/services/vigil-schema.nix { lib = nixpkgs.lib; };
        contract = schema.parse ../hosts/sancta-choir/vigil-contracts/doctrine-guard.toml;
        env = svc.serviceConfig.Environment or [ ];

        checks = {
          # The contract reads exactly the file the guard writes. A rename on
          # either side alone would leave vigil stat-ing a path nothing writes:
          # NECITIT forever, never picat.
          contractReadsStamp =
            contract.verifica == "age" && contract.tinta == guard.stampPath
            && contract.prag == "26h" && contract.nivel == "incident";

          # The stamp is written by the guard unit after EVERY run, from the
          # guard's own StateDirectory (the only path it may write), and the
          # script is told where through the same option.
          stopPostWritesStamp =
            nixpkgs.lib.hasSuffix "sancta-doctrine-guard-stamp.sh" (svc.serviceConfig.ExecStopPost or "")
            && builtins.elem "SANCTA_DOCTRINE_STAMP=${guard.stampPath}" env
            && nixpkgs.lib.hasPrefix "/var/lib/${svc.serviceConfig.StateDirectory or "<none>"}/" guard.stampPath
            && (svc.serviceConfig.StateDirectoryMode or null) == "0755";

          # Writing the stamp did not buy the guard any write on the soul
          # volume: it still asserts, never repairs.
          soulStillReadOnly =
            (svc.serviceConfig.ReadOnlyPaths or [ ]) == [ soulRoot ]
            && !(svc.serviceConfig ? ReadWritePaths);

          # The point of the design: vigil on choir executes nothing.
          noCommandGrant =
            choir.services.vigil.cmdAllow == [ ]
            && choir.systemd.services.vigil.environment.VIGIL_CMD_ALLOW == "[]";

          # A pre-created stamp would read verde before the guard ever ran,
          # i.e. fabricated success (same rule as last-channel-ok in
          # tests/vigil-module.nix). Only a clean run may create it.
          noFabricatedStamp =
            builtins.all (rule: !(nixpkgs.lib.hasInfix guard.stampPath rule)) (choir.systemd.tmpfiles.rules or [ ]);
        };

        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir doctrine-guard vigil stamp — failed checks: ${builtins.toJSON failed}";

    # The two SOC alarms (modules/services/soc-vigil-alarms.nix) hold only as
    # RELATIONS: contract tinta == module stamp path, the evaluator's argv ==
    # the facts it filters on (soc-in-a-box's
    # neverBan), and the absences (no OnFailure, no cmd grant, no pre-made
    # stamp). Each can break while every unit still evaluates and vigil still
    # reports something, so each is pinned here. The rules themselves are
    # exercised by tests/test_soc_vigil_alarms.py (flake check soc-vigil-alarms).
    soc-vigil-alarms-choir =
      let
        choir = self.nixosConfigurations.sancta-choir.config;
        lib = nixpkgs.lib;
        alarms = choir.services.soc-vigil-alarms;
        schema = import ../modules/services/vigil-schema.nix { inherit lib; };
        audit = schema.parse ../hosts/sancta-choir/vigil-contracts/soc-audit.toml;
        bans = schema.parse ../hosts/sancta-choir/vigil-contracts/soc-bans.toml;
        bansHealth = schema.parse ../hosts/sancta-choir/vigil-contracts/soc-bans-health.toml;
        watchdog = choir.systemd.services.soc-audit-watchdog;
        watchdogTimer = choir.systemd.timers.soc-audit-watchdog;
        auditTimer = choir.systemd.timers.soc-alarm-audit.timerConfig;
        auditBootGrace = seconds auditTimer.OnBootSec + seconds auditTimer.AccuracySec
          + seconds aSvc.serviceConfig.TimeoutStartSec;
        publicContracts = lib.concatMap
          (dir: map (name: schema.parse (dir + "/${name}"))
            (lib.filter (lib.hasSuffix ".toml") (builtins.attrNames (builtins.readDir dir))))
          (lib.filter builtins.isPath choir.services.vigil.contractsDirs);
        contracts = lib.listToAttrs (map (c: lib.nameValuePair c.nume c) publicContracts);
        reportOnly = lib.filterAttrs (_: c: (c.page or true) == false) contracts;
        watchdogContract = name: stamp:
          let c = contracts.${name};
          in c.verifica == "age" && c.tinta == "/var/lib/${watchdog.serviceConfig.StateDirectory}/${stamp}"
            && c.nivel == "incident" && c.page && c.picat_dupa == 1 && c.prag == "15m";
        # Every report-only contract needs an explicit evaluator-to-pager
        # mapping. Adding another suppressed row must extend this wiring.
        pagingHealth = {
          soc-audit = audit.tinta == alarms.auditStampPath
            && lib.hasSuffix " audit-stamp" aSvc.serviceConfig.ExecStopPost
            && lib.hasSuffix " audit-watchdog --boot-grace-seconds ${toString auditBootGrace}" watchdog.serviceConfig.ExecStart
            && watchdogContract "soc-audit-deadman" "audit-deadman-clean"
            && builtins.elem "timers.target" watchdogTimer.wantedBy
            && !(watchdogTimer.timerConfig ? Unit)
            && watchdogTimer.timerConfig.OnUnitActiveSec == "5min"
            && watchdog.requires == [ ] && watchdog.wants == [ ]
            && watchdog.bindsTo == [ ] && watchdog.partOf == [ ];
        };
        aSvc = choir.systemd.services.soc-alarm-audit;
        bSvc = choir.systemd.services.soc-alarm-bans;
        argv = svc: svc.serviceConfig.ExecStart;
        chattr = builtins.unsafeDiscardStringContext "${self.nixosConfigurations.sancta-choir.pkgs.e2fsprogs}/bin/chattr";
        cscli = builtins.unsafeDiscardStringContext (lib.getExe' choir.services.crowdsec.package "cscli");
        envOf = svc: svc.serviceConfig.Environment or [ ];
        whitelist = (builtins.head choir.services.crowdsec.settings.parsers.s02Enrich).whitelist.cidr;
        ignoreIP = choir.services.fail2ban.ignoreIP;
        shape = c: path: c.verifica == "age" && c.tinta == path && c.nivel == "incident"
          && c.picat_dupa == 2 && c.prag == "20m";
        stampWired = svc: path: stampScript:
          lib.hasSuffix stampScript (svc.serviceConfig.ExecStopPost or "")
          && builtins.elem "SANCTA_DOCTRINE_STAMP=${path}" (envOf svc)
          && lib.hasPrefix "/var/lib/${svc.serviceConfig.StateDirectory or "<none>"}/" path
          && (svc.serviceConfig.StateDirectoryMode or null) == "0755"
          && (svc.serviceConfig.UMask or null) == "0077";
        names = builtins.fromJSON choir.systemd.services.vigil.environment.VIGIL_PUBLIC_NAMES;
        # "5min" / "2m" / "30s" -> seconds.
        seconds = str:
          let parts = builtins.match "([0-9]+) ?(min|m|s)" str;
          in lib.toInt (builtins.elemAt parts 0) * (if builtins.elemAt parts 1 == "s" then 1 else 60);
        startBound = timerName: svc:
          let t = choir.systemd.timers.${timerName}.timerConfig;
          in lib.max (seconds t.OnUnitActiveSec) (seconds svc.serviceConfig.TimeoutStartSec)
            + seconds t.AccuracySec;
        units = choir.services.sancta-statusline-refresh.units;

        checks = {
          enabled = alarms.enable;
          auditContract = shape audit alarms.auditStampPath;
          bansContract = shape bans alarms.bansStampPath;
          publicNames = builtins.elem "soc-audit" names && builtins.elem "soc-bans" names
            && builtins.elem "soc-bans-health" names
            && builtins.elem "disk-root" names;
          # Paging: the option is the declared intent, the contract carries it.
          # Initial report-only rollout: audit off, bans on; the audit tile
          # carries a static coverage label.
          pagingPinned = (audit.page or true) == alarms.paging.audit
            && (bans.page or true) == alarms.paging.bans
            && alarms.paging.audit == false && alarms.paging.bans == true;
          auditLabel = (audit.label or "") == "coverage: partial; quiet = unverified" && !(bans ? label);
          auditStamp = stampWired aSvc alarms.auditStampPath " audit-stamp";
          reportOnlyHealthPages = choir.systemd.services.vigil.environment.VIGIL_SAY == "1"
            && lib.all (name: pagingHealth.${name} or false) (builtins.attrNames reportOnly);
          coverageAndRetentionPage =
            watchdogContract "soc-audit-coverage-gap" "audit-gap-clean"
            && watchdogContract "soc-audit-new-gap" "audit-newgap-clean"
            && watchdogContract "soc-audit-retention" "audit-retention-clean"
            && watchdogContract "soc-sessions" "sessions-hits-clean"
            && watchdogContract "soc-sessions-health" "sessions-clean";
          sessionsNote = let c = contracts.soc-sessions-note; in
            c.verifica == "age" && c.nivel == "nota" && c.page && c.picat_dupa == 1 && c.prag == "15m"
            && c.tinta == "/var/lib/${watchdog.serviceConfig.StateDirectory}/sessions-declared-clean";
          sessionsUnit = let s = choir.systemd.services.soc-alarm-sessions.serviceConfig; in
            lib.hasInfix " --declarer alexandrus-macbook-air.tail4249a9.ts.net.:alexandru-savinov@github" s.ExecStart
            && lib.hasInfix " --settle 120 " s.ExecStart
            && lib.hasSuffix " sessions-stamp --hold 900" s.ExecStopPost;
          watchdogBeforeVigil = builtins.elem "vigil.service" watchdog.wantedBy
            && builtins.elem "vigil.service" watchdog.before;
          auditRetention = with choir.security.auditd.settings;
            max_log_file == 64 && num_logs == 8 && max_log_file_action == "ROTATE"
            && space_left == 4096 && space_left_action == "syslog" && admin_space_left_action == "suspend";
          bansStamp = stampWired bSvc alarms.bansStampPath "soc-bans-stamp.sh"
            && builtins.elem "SOC_HEALTH_STAMP=${alarms.bansHealthStampPath}" (envOf bSvc);
          bansHealthContract = shape bansHealth alarms.bansHealthStampPath && bansHealth.page
            && lib.hasPrefix "/var/lib/${bSvc.serviceConfig.StateDirectory}/" alarms.bansHealthStampPath;

          # No audit exemption for any key read: the council options, flags
          # and secrets-path environment are gone.
          noCouncilExemption = !(alarms ? councilKey)
            && !(lib.hasInfix "--council" (argv aSvc))
            && !(lib.any (e: lib.hasPrefix "SOC_SECRETS_" e) (envOf aSvc));

          # Trail health expects exactly the watches soc-in-a-box declares.
          expectedWatches =
            lib.hasInfix "--expect-watch ${choir.age.secretsMountPoint}:rwa:agenix-secrets" (argv aSvc)
            && lib.hasInfix "--expect-watch /etc/sudoers:wa:sudoers" (argv aSvc)
            && lib.hasInfix "--auditctl " (argv aSvc);

          # Free-space floors for the audit log filesystem, from options.
          auditDiskFloors = alarms.auditDisk.warnGiB == 10 && alarms.auditDisk.failGiB == 5
            && alarms.auditDisk.inodeFailPercent == 5
            && lib.hasInfix "--disk-warn-bytes 10737418240 --disk-fail-bytes 5368709120 --inode-fail-percent 5" (argv aSvc);

          # A quiet window counts only while the trail is live: both the
          # daemon and the rules unit must be required active by the script.
          trailLivenessGate =
            lib.hasInfix "--require-active auditd.service --require-active audit-rules-nixos.service" (argv aSvc)
            && lib.hasInfix "/bin/systemctl " (argv aSvc);

          # Home = the exact neverBan list both engines exempt.
          neverBanIsBothEngines =
            lib.hasInfix "--cidrs ${lib.concatStringsSep "," ignoreIP}" (argv bSvc)
            && lib.all (cidr: builtins.elem cidr ignoreIP) whitelist
            && lib.all (cidr: builtins.elem cidr whitelist) ignoreIP
            && builtins.elem "100.64.0.0/10" whitelist;

          # A stamp is freshened only by a clean run's ExecStopPost and nothing
          # invalidates it before a run, so a hung or failing writer is bounded by
          # age alone. Allow for a full run and the longest interval between
          # two starts, including the timer's accuracy window.
          stampAgeBound = lib.all
            (u: startBound u.timer u.svc + seconds u.svc.serviceConfig.TimeoutStartSec < seconds u.contract.prag)
            [
              { timer = "soc-alarm-audit"; svc = aSvc; contract = audit; }
              { timer = "soc-alarm-bans"; svc = bSvc; contract = bans; }
              { timer = "soc-alarm-bans"; svc = bSvc; contract = bansHealth; }
            ];

          # One failed run between two good ones is normal (picat_dupa = 2 absorbs
          # it), so the coverage-gap limit must exceed two start intervals,
          # including when a timeout overruns the scheduled tick.
          maxGapAboveTwoPeriods =
            let m = builtins.match ".*--max-gap ([0-9]+).*" (argv aSvc);
            in m != null
              && lib.toInt (builtins.head m) > 2 * startBound "soc-alarm-audit" aSvc;

          # Both run every 5 minutes from timers.target, as root oneshots.
          timers = lib.all
            (n: (choir.systemd.timers.${n}.timerConfig.OnUnitActiveSec or null) == "5min"
              && builtins.elem "timers.target" choir.systemd.timers.${n}.wantedBy)
            [ "soc-alarm-audit" "soc-alarm-bans" ];
          oneshotRoot = lib.all (svc: svc.serviceConfig.Type == "oneshot" && !(svc.serviceConfig ? User)) [ aSvc bSvc ];
          # MemoryDenyWriteExecute is off ONLY for the bans unit (cscli's
          # WebAssembly compiler needs executable memory); the audit unit keeps it.
          mdweScoped = aSvc.serviceConfig.MemoryDenyWriteExecute == true
            && bSvc.serviceConfig.MemoryDenyWriteExecute == false;

          # The audit evaluator needs no network. The ban
          # evaluator only loopback (LAPI) and one read capability.
          auditSandbox = (aSvc.serviceConfig.PrivateNetwork or false)
            && lib.hasInfix "--chattr ${chattr}" (argv aSvc)
            && aSvc.serviceConfig.CapabilityBoundingSet == [ "CAP_AUDIT_CONTROL" "CAP_DAC_OVERRIDE" "CAP_LINUX_IMMUTABLE" ]
            && aSvc.serviceConfig.ProtectSystem == "strict";
          bansSandbox = bSvc.serviceConfig.IPAddressDeny == "any"
            && bSvc.serviceConfig.IPAddressAllow == "localhost"
            && bSvc.serviceConfig.CapabilityBoundingSet == [ "CAP_DAC_READ_SEARCH" ]
            && bSvc.serviceConfig.ProtectSystem == "strict";
          bansCscli = lib.hasInfix "--cscli ${cscli} " (argv bSvc)
            && builtins.match ".*--cscli-config /nix/store/[a-z0-9]{32}-soc-alarm-cscli-config/config\\.yaml .*" (argv bSvc) != null;

          # Zero other notifications: vigil is the only voice.
          noOnFailure = (aSvc.onFailure or [ ]) == [ ] && (bSvc.onFailure or [ ]) == [ ]
            && !(aSvc.unitConfig ? OnFailure) && !(bSvc.unitConfig ? OnFailure);
          noCommandGrant = choir.services.vigil.cmdAllow == [ ];
          noFabricatedStamp = builtins.all
            (rule: !(lib.hasInfix "soc-vigil-alarms" rule))
            (choir.systemd.tmpfiles.rules or [ ]);
          onStatusBar = builtins.elem "soc-alarm-audit.service" units
            && builtins.elem "soc-alarm-bans.service" units;
        };

        failed = builtins.attrNames (lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir soc-vigil-alarms wiring — failed checks: ${builtins.toJSON failed}";

    # Negative arm: without soc-in-a-box's engines the alarms refuse to
    # evaluate, by THEIR assertion (not by some unrelated eval error, which a
    # bare shouldFail could not tell apart). Positive arm: choir, above.
    # namedAccounts must name declared users: a typo fails at eval, not as a
    # permanently erroring audit evaluator on the host.
    soc-vigil-alarms-named-accounts-declared =
      let
        cfg = evalConfig {
          modules = [
            ../modules/services/soc-vigil-alarms.nix
            { services.soc-vigil-alarms = { enable = true; namedAccounts = [ "no-such-user" ]; }; }
          ];
        };
        prefix = "services.soc-vigil-alarms.namedAccounts: every name must be a declared user";
        fires = nixpkgs.lib.any (a: !a.assertion && nixpkgs.lib.hasPrefix prefix a.message) cfg.assertions;
        heldOnChoir = nixpkgs.lib.any (a: a.assertion && nixpkgs.lib.hasPrefix prefix a.message)
          self.nixosConfigurations.sancta-choir.config.assertions;
      in
      if fires && heldOnChoir then true
      else builtins.throw "FAIL: soc-vigil-alarms namedAccounts assertion (fires=${toString fires}, heldOnChoir=${toString heldOnChoir})";

    soc-vigil-alarms-requires-soc-in-a-box =
      let
        cfg = evalConfig {
          modules = [
            ../modules/services/soc-vigil-alarms.nix
            { services.soc-vigil-alarms.enable = true; }
          ];
        };
        prefix = "services.soc-vigil-alarms evaluates soc-in-a-box's engines";
        fires = nixpkgs.lib.any (a: !a.assertion && nixpkgs.lib.hasPrefix prefix a.message) cfg.assertions;
        heldOnChoir = nixpkgs.lib.any (a: a.assertion && nixpkgs.lib.hasPrefix prefix a.message)
          self.nixosConfigurations.sancta-choir.config.assertions;
      in
      if fires && heldOnChoir then true
      else builtins.throw "FAIL: soc-vigil-alarms soc-in-a-box assertion (fires=${toString fires}, heldOnChoir=${toString heldOnChoir})";

    # Negative arm 1 — the length check the mirror's own assertion cannot make.
    # services.sancta-soul-mirror asserts only that every entry LOOKS like a key
    # (`builtins.all` over a prefix test), which passes on a one-entry list and
    # on an empty one. Reusing that list without a length check would ship an
    # archive one lost key away from unreadable, and nothing would say so until
    # a restore was attempted.
    sancta-transcript-archive-single-recipient-rejected =
      shouldFail "transcript-archive: rejects a single-recipient list"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-soul-mirror.nix
            ../modules/services/sancta-transcript-archive.nix
            {
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-soul-mirror = {
                enable = true;
                # One entry, and a REAL key shape — so the mirror's own prefix
                # assertion passes and only the length check can catch it.
                recipients = [ "age1d3qlm08ncrd5ksk4mzypzlx7n8lge2yqd0ejsfvcanz03a9g3csqq2pwtq" ];
              };
              services.sancta-transcript-archive.enable = true;
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # Negative arm 2 — the zero-knowledge invariant, made unrepresentable rather
    # than merely forbidden. rpi5's puller asks for remoteDir = "/", so anything
    # under the published directory leaves this host on the next pull. A
    # stateDir moved inside it would publish the canonical plaintext manifest —
    # project names, session ids, sizes, a timeline — with every unit still
    # green and no check anywhere failing. It must fail at build time.
    sancta-transcript-archive-plaintext-state-in-published-dir-rejected =
      shouldFail "transcript-archive: rejects a stateDir under the published mirror dir"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-soul-mirror.nix
            ../modules/services/sancta-transcript-archive.nix
            {
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-soul-mirror.enable = true;
              services.sancta-transcript-archive = {
                enable = true;
                stateDir = "/var/lib/sancta/soul-mirror/transcript-archive";
              };
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # Negative arm 3 — the same relation read the other way. Objects written
    # OUTSIDE the mirror's localDir are unreachable by the forced rrsync
    # command, so rpi5 never pulls them: the archive would look complete on the
    # host it is meant to be a backup OF, and exist nowhere else.
    sancta-transcript-archive-published-outside-mirror-rejected =
      shouldFail "transcript-archive: rejects a publishedDir outside the mirror's localDir"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-soul-mirror.nix
            ../modules/services/sancta-transcript-archive.nix
            {
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-soul-mirror.enable = true;
              services.sancta-transcript-archive = {
                enable = true;
                publishedDir = "/var/lib/sancta/soul-archive";
              };
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # Negative arm 4 — without the mirror there is no published directory, no
    # 0700 tmpfiles rule for it and no rrsync endpoint. The unit would write
    # ciphertext into a directory nothing serves and nothing pulls: a backup
    # that exists only on the host it is backing up.
    sancta-transcript-archive-without-mirror-rejected =
      shouldFail "transcript-archive: requires the soul-mirror (endpoint + published dir)"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-soul-mirror.nix
            ../modules/services/sancta-transcript-archive.nix
            {
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-soul-mirror.enable = false;
              services.sancta-transcript-archive.enable = true;
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # Negative arm 5 — codex P2 on #578. publishedDir sits under the mirror's
    # mode-0700 localDir, so an archive user that differs from the mirror's
    # cannot traverse the parent: tmpfiles would create the child for the
    # archive user and every run would then fail at its first
    # published-directory access — a permanently failing timer that eval
    # could have refused.
    sancta-transcript-archive-user-mismatch-rejected =
      shouldFail "transcript-archive: rejects a user different from the mirror's"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-soul-mirror.nix
            ../modules/services/sancta-transcript-archive.nix
            {
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-soul-mirror.enable = true;
              services.sancta-transcript-archive = {
                enable = true;
                user = "archiveuser";
              };
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
              users.users.archiveuser = {
                isSystemUser = true;
                group = "archiveuser";
              };
              users.groups.archiveuser = { };
            }
          ];
        };

    # Negative arm 6 — codex P2 on #578, the read-only-source contract. A
    # stateDir inside the transcript tree would put that subtree in
    # ReadWritePaths (defeating the sandbox guarantee the module header
    # promises) and would additionally feed the producer its own plaintext
    # manifest as a `*.jsonl` scan input on the next beat.
    sancta-transcript-archive-state-in-source-rejected =
      shouldFail "transcript-archive: rejects a stateDir inside the source tree"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-soul-mirror.nix
            ../modules/services/sancta-transcript-archive.nix
            {
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-soul-mirror.enable = true;
              services.sancta-transcript-archive = {
                enable = true;
                stateDir = "/var/lib/sancta/.claude/projects/archive-state";
              };
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # ── sancta-archive-deadman ────────────────────────────────────
    # The watcher for the watchers. Producer, mirror and every wq-tick guard
    # of the archive are all gated on the soul mount, so a LUKS volume that
    # fails to unlock silences producer AND guards together (2026-08-23
    # review, confidence 93). This unit's value is exactly its LACK of
    # dependencies — which makes "someone adds the mount gate back for
    # consistency with the family" the one refactor these checks must turn
    # into a red build.
    sancta-archive-deadman-choir-wiring =
      let
        choir = self.nixosConfigurations.sancta-choir.config;
        svc = choir.systemd.services.sancta-archive-deadman;
        timer = choir.systemd.timers.sancta-archive-deadman;
        soulRoot = toString choir.services.sancta-soul-volume.mountPoint;
        heartbeat = "/var/lib/sancta/transcript-archive/last-run.json";
        env = svc.serviceConfig.Environment or [ ];
        execStart = toString (svc.serviceConfig.ExecStart or "");

        # The scheduling slack, read back off the RENDERED unit ("<n>s" is the
        # only form the module writes; anything else parses to null and fails
        # slackSingleSourced below rather than being guessed at).
        spanSec =
          v:
          let
            m = builtins.match "([0-9]+)s" (toString v);
          in
          if m == null then null else nixpkgs.lib.toInt (builtins.head m);
        rdSec = spanSec (timer.timerConfig.RandomizedDelaySec or "");
        accSec = spanSec (timer.timerConfig.AccuracySec or "");
        toSec = spanSec (svc.serviceConfig.TimeoutStartSec or "");
        slackKnown = rdSec != null && accSec != null && toSec != null;
        slack = if slackKnown then rdSec + accSec + toSec else 0;
        script = builtins.readFile execStart;

        checks = {
          # THE POINT: no soul-mount coupling of ANY kind. Condition, wants,
          # requires and after are each checked separately because each is a
          # separate way the "consistency" refactor could arrive.
          noMountCondition = (svc.unitConfig.ConditionPathIsMountPoint or null) == null;
          noMountRequires = !(builtins.elem "sancta-soul-mount.service" (svc.requires or [ ]));
          noMountAfter = !(builtins.elem "sancta-soul-mount.service" (svc.after or [ ]));
          noMountWants = !(builtins.elem "sancta-soul-mount.service" (svc.wants or [ ]));

          # No onFailure chain either: sancta-soul-mirror-alert@ writes its
          # feed line via a tool ON the soul volume. Any hook here hands the
          # dead-man a dependency; the red unit itself is the whole alarm.
          noFailureChain = (svc.onFailure or [ ]) == [ ];

          # ENTIRELY store-backed — this is what makes unit-script-refs a
          # real check for it, where the soul-side ExecStarts are invisible.
          execIsStorePath = nixpkgs.lib.hasPrefix builtins.storeDir execStart;

          # CONTENT ts, not mtime: the script must ask jq for .ts and must
          # not read modification time anywhere — a hand `touch` on the
          # heartbeat may never turn this green (the statusline's stale
          # counter reading 7 for two nights behind a fresh mtime is the
          # scar). Read from the realised script bytes, not from intent.
          readsEmbeddedTs = nixpkgs.lib.hasInfix "jq" script && nixpkgs.lib.hasInfix ".ts" script;
          neverReadsMtime = !(nixpkgs.lib.hasInfix "stat " script) && !(nixpkgs.lib.hasInfix "%Y" script);
          checksMountpoint = nixpkgs.lib.hasInfix "mountpoint" script;

          # WRITES NOTHING, structurally: strict sandbox, EMPTY writable set.
          # The soul volume may be the thing that is absent; a watcher that
          # writes anywhere can fail for reasons that are not its message.
          writesNothing =
            (svc.serviceConfig.ProtectSystem or "") == "strict"
            && (svc.serviceConfig.ReadWritePaths or [ ]) == [ ];

          noNetwork = (svc.serviceConfig.RestrictAddressFamilies or [ ]) == [ "AF_UNIX" ];

          # THE CROSS-MODULE RELATION AS A TEST, not as a coupling: the
          # module deliberately hardcodes its literals so it evaluates in a
          # world where soul-volume / transcript-archive are broken or gone.
          # Drift between the literals and the real options lands HERE.
          soulMountMatchesVolume =
            builtins.elem "SANCTA_DEADMAN_SOUL_MOUNT=${soulRoot}" env;
          heartbeatMatchesArchiveState =
            builtins.elem "SANCTA_DEADMAN_HEARTBEAT=${heartbeat}" env
            && heartbeat == "${choir.services.sancta-transcript-archive.stateDir}/last-run.json";

          # 3 days: one day AFTER the soul-gated archive-check guard's ~2-day
          # threshold — so this firing first always means the primary guard
          # was silent too, which is exactly the story worth a red unit.
          maxAgeIsThreeDays = builtins.elem "SANCTA_DEADMAN_MAX_AGE_SEC=259200" env;

          # The heartbeat must live OFF the soul volume, or the dead-man's
          # evidence depends on the mount it watches.
          heartbeatOffSoul = !(nixpkgs.lib.hasPrefix "${soulRoot}/" heartbeat);

          # Daily + Persistent, after the producer's 04:20(+20min) slot.
          timerDaily = (timer.timerConfig.OnCalendar or "") == "*-*-* 07:10:00";
          catchesUp = (timer.timerConfig.Persistent or false) == true;

          # Surfaced in the status bar for the mounted-but-stale case (in the
          # mount-absent case the refresher itself may be silent, and
          # systemctl --failed + the journal remain the dependency-free alarm).
          statuslineSurfaced =
            builtins.elem "sancta-archive-deadman.service"
              choir.services.sancta-statusline-refresh.units;
        };

        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir archive-deadman wiring — failed checks: ${builtins.toJSON failed}";

    # The module must evaluate with NO soul-volume, NO mirror, NO archive
    # module in sight — standing alone in a broken world is its purpose.
    sancta-archive-deadman-minimal = shouldEval "archive-deadman: minimal config, no soul modules" {
      modules = [
        ../modules/services/sancta-archive-deadman.nix
        {
          services.sancta-archive-deadman.enable = true;
          users.users.sancta = {
            isSystemUser = true;
            group = "sancta";
          };
          users.groups.sancta = { };
        }
      ];
    };

    # Negative arm — the relation as an assertion (the 2026-07-31 lesson: the
    # defect class hides in RELATIONS between settings). A heartbeat
    # re-pointed under the soul mount quietly rebuilds the shared-gate defect:
    # the watcher's evidence vanishes together with the thing it watches.
    sancta-archive-deadman-heartbeat-on-soul-rejected =
      shouldFail "archive-deadman: rejects a heartbeat under the soul mount"
        {
          modules = [
            ../modules/services/sancta-archive-deadman.nix
            {
              services.sancta-archive-deadman = {
                enable = true;
                heartbeatFile = "/var/lib/sancta/.claude/transcript-archive/last-run.json";
              };
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # ── sancta-absent-guard ───────────────────────────────────────
    # The clock the house's absence guard never had (2026-09-26). It is the
    # DELIBERATE OPPOSITE of sancta-archive-deadman above, and both directions
    # are pinned here so that "make these two consistent" fails the build in
    # whichever direction someone tries it:
    #   the dead-man must keep NO mount gate (its job is to speak when the
    #   volume is absent), and this one must KEEP one (every input it has is on
    #   the volume, so without the mount it could only report seven MISSING
    #   producers and mean "the volume is not here" — an alarm the dead-man
    #   already owns and owns better).
    sancta-absent-guard-choir-wiring =
      let
        choir = self.nixosConfigurations.sancta-choir.config;
        svc = choir.systemd.services.sancta-absent-guard;
        timer = choir.systemd.timers.sancta-absent-guard;
        soulRoot = toString choir.services.sancta-soul-volume.mountPoint;
        indexRoot = "${soulRoot}/index";
        cfg = choir.services.sancta-absent-guard;
        env = svc.serviceConfig.Environment or [ ];
        execStart = toString (svc.serviceConfig.ExecStart or "");

        # The scheduling slack, read back off THIS unit's rendered timer/service
        # (mirrors the archive-deadman block above, but against sancta-absent-
        # guard's own svc/timer — "<n>s" is the only form the module writes;
        # anything else parses to null and fails slackSingleSourced below
        # rather than being guessed at).
        spanSec =
          v:
          let
            m = builtins.match "([0-9]+)s" (toString v);
          in
          if m == null then null else nixpkgs.lib.toInt (builtins.head m);
        rdSec = spanSec (timer.timerConfig.RandomizedDelaySec or "");
        accSec = spanSec (timer.timerConfig.AccuracySec or "");
        toSec = spanSec (svc.serviceConfig.TimeoutStartSec or "");
        slackKnown = rdSec != null && accSec != null && toSec != null;
        slack = if slackKnown then rdSec + accSec + toSec else 0;

        # NOTE: unlike the archive-deadman block above, this one does NOT
        # readFile the ExecStart script. That one can, because its ExecStart is
        # a bare store path; here it is "<store script> <off-store guard>", and
        # every Nix string op that would extract the first token (splitString,
        # match) STRIPS the store-path context — which is what makes readFile
        # realise the script in the first place (tests/unit-script-refs.nix's
        # header is the worked example). The script's BEHAVIOUR is asserted
        # where it belongs anyway: tests/sancta-absent-guard.nix runs this very
        # ExecStart against fixtures and pins each exit code and message.
        checks = {
          # THE GATE, in all three forms it could be removed.
          hasMountCondition = (svc.unitConfig.ConditionPathIsMountPoint or null) == soulRoot;
          hasMountRequires = builtins.elem "sancta-soul-mount.service" (svc.requires or [ ]);
          hasMountAfter = builtins.elem "sancta-soul-mount.service" (svc.after or [ ]);

          # …and the dead-man must still NOT have it. Asserted from HERE too,
          # so the "consistency" refactor fails even if someone edits only this
          # family's newest member and reasons outward from it.
          deadmanStillUngated =
            (choir.systemd.services.sancta-archive-deadman.unitConfig.ConditionPathIsMountPoint or null) == null;

          # The wrapper is store-backed — that is what makes
          # tests/unit-script-refs.nix a real check for it, where the soul-side
          # guard it invokes is structurally invisible.
          execIsStorePath = nixpkgs.lib.hasPrefix builtins.storeDir execStart;

          # …and the guard arrives as ARGV, not through Environment=. That is
          # what keeps the unit in scope for tests/execstart-path-contract.nix
          # and so forces a committed $PATH contract for the guard's own
          # shebang — the #564 class (bash missing from PATH) with paperwork.
          guardPassedAsArgv = nixpkgs.lib.hasInfix " ${cfg.guardScript}" execStart;
          guardNotHiddenInEnv =
            !(nixpkgs.lib.any (e: nixpkgs.lib.hasSuffix "=${cfg.guardScript}" e) env);

          # Inputs on the soul volume — the premise the gate rests on.
          guardOnSoul = nixpkgs.lib.hasPrefix "${soulRoot}/" cfg.guardScript;
          tableOnSoul = nixpkgs.lib.hasPrefix "${soulRoot}/" cfg.producersTable;
          tableInEnv = builtins.elem "SANCTA_ABSENT_PRODUCERS=${cfg.producersTable}" env;

          # THE CADENCE RELATION, single-sourced. The timer period and the
          # number the wrapper checks against the guard's own max_age must be
          # the SAME option, or they are two settings that can drift — the
          # exact class this module is built around.
          cadenceSingleSourced =
            (timer.timerConfig.OnUnitActiveSec or "") == "${toString cfg.intervalSeconds}s"
            && builtins.elem "SANCTA_ABSENT_INTERVAL_SEC=${toString cfg.intervalSeconds}" env;

          # The slack the wrapper adds to the interval is the SUM of the three
          # values systemd is actually given — derived here from the rendered
          # timer and service, not typed, so a change to any one of them that
          # is not carried into the wrapper fails the build.
          slackSingleSourced =
            slackKnown && builtins.elem "SANCTA_ABSENT_SLACK_SEC=${toString slack}" env;

          # …and interval + slack must fit the guard's own 6h self-window: a
          # beat that lands late by the randomized delay, the accuracy window
          # and a full run must still find the marker inside max_age (PR #614
          # review: the old `interval <= 21600` let an interval of exactly 6h
          # through, and the jitter then manufactured the alarm). 6h is read
          # off the live producers.json row, which no build can see, so the
          # literal is pinned here and the relation itself is re-checked at
          # RUNTIME on every beat.
          cadenceUnderSelfWindow = slackKnown && cfg.intervalSeconds + slack <= 21600;

          # A host that was off is exactly when producers went quiet unnoticed.
          beatsAfterBoot = (timer.timerConfig.OnBootSec or "") != "";
          timerArmed = builtins.elem "timers.target" (timer.wantedBy or [ ]);

          # The marker's directory must be writable or the guard's own
          # tmp+rename fails, the marker ages, and the guard reports ITSELF
          # stale forever — a red unit that means nothing but its own sandbox
          # (the register-history EROFS scar, 2026-08-23).
          markerDirWritable =
            builtins.elem "-${indexRoot}/" (svc.serviceConfig.ReadWritePaths or [ ]);
          stillSandboxed = (svc.serviceConfig.ProtectSystem or "") == "strict";

          # The guard's shebang interpreter must be on the unit's PATH. This is
          # the #564 shape verbatim; the contract file declares it, this asserts
          # the module actually provisions it.
          pathHasBash =
            nixpkgs.lib.any (p: (p.pname or "") == "bash-interactive" || (p.pname or "") == "bash")
              (svc.path or [ ]);
          pathHasJq = nixpkgs.lib.any (p: (p.pname or "") == "jq") (svc.path or [ ]);
          pathHasFind = nixpkgs.lib.any (p: (p.pname or "") == "findutils") (svc.path or [ ]);

          # No onFailure chain: every alert path in this house runs through a
          # tool on the soul volume, so a hook here would hand the guard a
          # dependency on the substrate it is watching. The red unit plus the
          # bar is the whole alarm.
          noFailureChain = (svc.onFailure or [ ]) == [ ];

          statuslineSurfaced =
            builtins.elem "sancta-absent-guard.service"
              choir.services.sancta-statusline-refresh.units;
        };

        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir absent-guard wiring — failed checks: ${builtins.toJSON failed}";

    # ── Host GitHub credential ───────────────────────────────────
    host-github-credential =
      let
        inherit (nixpkgs) lib;
        user = "github-test";
        group = "github-test-group";
        secretName = "github-test-pat";
        file = "/var/lib/github-test/ciphertext.age";
        runtimePath = "/var/lib/github-test/runtime-pat";
        etcPath = "host-github-credential/${user}/gh";
        existingInclude = pkgs.writeText "existing.gitconfig" ''
          [core]
            autocrlf = false
        '';
        fixture = modules: evalConfig {
          modules = [
            self.inputs.agenix.nixosModules.default
            self.inputs.home-manager.nixosModules.home-manager
            ../modules/services/host-github-credential.nix
            {
              users.groups.${group} = { };
              users.users.${user} = { inherit group; isNormalUser = true; };
              home-manager.useGlobalPkgs = true;
              home-manager.users.${user} = {
                home.stateVersion = "25.11";
                programs.git = {
                  enable = true;
                  settings.user.name = "Test Account";
                  includes = [{ path = existingInclude; }];
                };
              };
              services.host-github-credential = { inherit user secretName file; };
            }
          ] ++ modules;
        };
        off = fixture [ ];
        on = fixture [{
          services.host-github-credential.enable = true;
          age.identityPaths = [ "/var/lib/github-test/host-key" ];
          age.secrets.${secretName}.path = runtimePath;
        }];
        secret = on.age.secrets.${secretName};
        hm = on.home-manager.users.${user};
        offHome = off.home-manager.users.${user};
        inherit (on.services.host-github-credential) launcherPath;
        launcher = lib.findFirst (p: (p.meta.mainProgram or "") == "gh") null hm.home.packages;
        include = (lib.last hm.programs.git.includes).path;
        gitConfig = hm.xdg.configFile."git/config".text;
        gitINI = lib.generators.toGitINI;
        checks = {
          disabledIsInert = !off.services.host-github-credential.enable
            && off.services.host-github-credential.launcherPath == null
            && off.age.secrets == { }
            && !(builtins.hasAttr etcPath off.environment.etc)
            && builtins.length offHome.programs.git.includes == 1
            && lib.all (p: (p.meta.mainProgram or "") != "gh") offHome.home.packages;
          ageFilePermissions = secret.file == file && secret.owner == user
            && secret.group == group && secret.mode == "0400";
          launcherPinned = launcher != null && launcherPath == "/etc/${etcPath}"
            && on.environment.etc.${etcPath}.source == lib.getExe launcher
            && launcher.gh == lib.getExe launcher.managedGh
            && launcher.credential == runtimePath;
          onlyDeclaredHelper = gitConfig == lib.concatStringsSep "\n" [
            (gitINI { user.name = "Test Account"; })
            (gitINI { include.path = toString existingInclude; })
            (gitINI { include.path = toString include; })
          ] && include.text == ''
            # ~/.gitconfig and repository-local config can add helpers after this reset.
            [credential "https://github.com"]
              helper =
              helper = ${launcherPath} auth git-credential
          '';
          noTokenInGeneratedText = lib.all (s: !lib.hasInfix "GH_TOKEN" s) [
            launcher.buildPhase
            include.text
            gitConfig
          ] && !(on.environment.variables ? GH_TOKEN)
          && lib.all
            (unit: !lib.hasInfix "GH_TOKEN" (builtins.toJSON [
              unit.environment
              (unit.serviceConfig.Environment or [ ])
              (unit.serviceConfig.EnvironmentFile or [ ])
            ]))
            (builtins.attrValues on.systemd.services);
        };
        failed = builtins.attrNames (lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then forceEval on && forceEval off
      else builtins.throw "FAIL: host GitHub credential — failed checks: ${builtins.toJSON failed}";

    # ── sancta-soc-page ───────────────────────────────────────────
    sancta-soc-page-choir-wiring = checkSocPageChoirWiring self.nixosConfigurations.sancta-choir;

    sancta-soc-page-choir-wiring-with-credential = checkSocPageChoirWiring socPageChoirWithTestSecret;

    sancta-soc-page-github-credential =
      let
        lib = nixpkgs.lib;
        choir = self.nixosConfigurations.sancta-choir;
        testSecret = socPageTestSecret;
        off =
          if choir.config.services.sancta-soc-page.githubTokenSecret == null then choir.config
          else (socPageChoirWithSecret null).config;
        on = socPageChoirWithTestSecret.config;
        offSvc = off.systemd.services.sancta-soc-page;
        onSvc = on.systemd.services.sancta-soc-page;
        ageSecret = on.age.secrets.${testSecret};
        ghShim = builtins.head onSvc.path;
        offEnv = offSvc.serviceConfig.Environment;
        onEnv = onSvc.serviceConfig.Environment;
        onPath = lib.splitString ":" onSvc.environment.PATH;
        unsetEnv = onSvc.serviceConfig.UnsetEnvironment;
        checks = {
          defaultOff = choir.options.services.sancta-soc-page.githubTokenSecret.default == null;
          noDefaultCredential = !(offSvc.serviceConfig ? LoadCredential);
          onlyOneSecretAdded = builtins.attrNames (builtins.removeAttrs on.age.secrets [ testSecret ])
            == builtins.attrNames off.age.secrets && !(builtins.hasAttr testSecret off.age.secrets);
          execStartUnchanged = offSvc.serviceConfig.ExecStart
            == "${choir.pkgs.bash}/bin/bash ${../modules/services/sancta-soc-page.sh}"
            && onSvc.serviceConfig.ExecStart == offSvc.serviceConfig.ExecStart;
          rootOnlySecret = ageSecret.owner == "root" && ageSecret.mode == "0400"
            && toString ageSecret.file == "${self}/secrets/${testSecret}.age";
          loadedBySystemd = onSvc.serviceConfig.LoadCredential == "github-token:${ageSecret.path}";
          noCoreOrSwap = onSvc.serviceConfig.LimitCORE == 0 && onSvc.serviceConfig.MemorySwapMax == 0
            && !(offSvc.serviceConfig ? LimitCORE) && !(offSvc.serviceConfig ? MemorySwapMax);
          hostStateReadable = !(onSvc.serviceConfig ? ProtectProc) && !(onSvc.serviceConfig ? ProcSubset);
          wrapperOnUnitPath = ghShim.meta.mainProgram == "gh"
            && builtins.head onPath == "${ghShim}/bin"
            && builtins.elem "${choir.pkgs.gh}/bin" (lib.splitString ":" offSvc.environment.PATH)
            && !lib.any (d: builtins.match ".*-gh-[0-9].*" d != null || lib.hasPrefix "/run/" d) onPath;
          readsRuntimeCredential = lib.hasInfix
            (builtins.unsafeDiscardStringContext "${../modules/services/sancta-soc-page-gh.sh} ${choir.pkgs.gh}/bin/gh /run/credentials/sancta-soc-page.service/github-token ")
            ghShim.text;
          noAmbientGhConfig = onSvc.serviceConfig.RuntimeDirectory == "sancta-soc-page::ro"
            && onSvc.serviceConfig.RuntimeDirectoryMode == "0700"
            && onEnv == (builtins.filter (v: !(lib.hasPrefix "HOME=" v)) offEnv) ++ [
            "HOME=/run/sancta-soc-page"
            "GH_CONFIG_DIR=/run/sancta-soc-page"
          ]
            && builtins.elem "-/var/lib/sancta/.config/gh" onSvc.serviceConfig.InaccessiblePaths;
          noTokenInUnitEnvironment = !(onSvc.serviceConfig ? EnvironmentFile)
            && lib.all (v: builtins.elem v unsetEnv && !(builtins.hasAttr v onSvc.environment)) [
            "CREDENTIALS_DIRECTORY"
            "GH_TOKEN"
            "GITHUB_TOKEN"
            "GH_ENTERPRISE_TOKEN"
            "GITHUB_ENTERPRISE_TOKEN"
          ];
        };
        failed = builtins.attrNames (lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir soc-page GitHub credential — failed checks: ${builtins.toJSON failed}";

    sancta-soc-page-null-without-agenix = shouldEval "soc-page enabled without agenix" {
      modules = [
        ../modules/services/sancta-soc-page.nix
        ({ lib, ... }: {
          options.services.sancta-soul-volume = lib.mkOption { type = lib.types.attrs; };
          options.services.sancta-soul-mirror = lib.mkOption { type = lib.types.attrs; };
          config = {
            services.sancta-soc-page.enable = true;
            services.sancta-soul-volume = { enable = true; mountPoint = "/var/lib/sancta/.claude"; };
            services.sancta-soul-mirror = { enable = true; };
          };
        })
      ];
    };

    # Negative arm for the galleryDir assertion, matched by MESSAGE so the arm
    # cannot pass on an unrelated eval error (bare shouldFail would): point the
    # gallery somewhere else and this module's own assertion must be the one
    # that fails — and on the unmodified host it must not.
    sancta-soc-page-gallery-mismatch-rejected =
      let
        failing =
          cfg:
          builtins.filter
            (
              a: !a.assertion && nixpkgs.lib.hasInfix "services.sancta-soc-page promotes into" a.message
            )
            cfg.assertions;
        moved =
          (self.nixosConfigurations.sancta-choir.extendModules {
            modules = [{ services.sancta-gallery.galleryDir = nixpkgs.lib.mkForce "/var/lib/sancta/elsewhere"; }];
          }).config;
      in
      if
        builtins.length (failing moved) == 1
        && failing self.nixosConfigurations.sancta-choir.config == [ ]
      then
        true
      else
        builtins.throw "FAIL: soc-page galleryDir assertion did not fire exactly when the gallery moved";

    # Negative arm for the module's own assertion: inputs moved OFF the soul
    # volume must be refused. ConditionPathIsMountPoint is a SKIP, not a
    # failure, so a unit gated on the mount whose real inputs live elsewhere
    # would go quiet with nothing red anywhere — the exact silence this module
    # exists to end, rebuilt by a one-line option override.
    sancta-absent-guard-offsoul-inputs-rejected =
      shouldFail "absent-guard: rejects a guard script outside the soul mount"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-absent-guard.nix
            {
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-absent-guard = {
                enable = true;
                guardScript = "/var/lib/sancta/elsewhere/bin/absent-guard";
              };
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    # A string-prefix test alone passes this: "${soulMount}/../../usr/bin/x"
    # starts with the required prefix even though it resolves straight back
    # out of the mount (PR #614 review). The assertion's noTraversal check is
    # what this pins — remove it and this arm goes from shouldFail to
    # shouldEval.
    sancta-absent-guard-traversal-rejected =
      shouldFail "absent-guard: rejects a '..' path segment even under the prefix"
        {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-absent-guard.nix
            {
              services.sancta-soul-volume = {
                enable = true;
                keyFile = "/run/agenix/soul-volume-key";
              };
              services.sancta-absent-guard = {
                enable = true;
                guardScript = "/var/lib/sancta/.claude/../../usr/bin/absent-guard";
              };
              users.users.sancta = {
                isSystemUser = true;
                group = "sancta";
              };
              users.groups.sancta = { };
            }
          ];
        };

    sancta-zmx-backend-alias-prefix =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        aliases = builtins.fromJSON cfg.environment.etc."agt-zmx-aliases.json".text;
      in
      if nixpkgs.lib.hasPrefix "sancta-" aliases.sancta.sancta
      then true
      else builtins.throw "FAIL: Sancta backend alias lost its resource-policy prefix";

    # ── claude-code-managed-settings ────────────────────────────────
    # /etc/claude-code/managed-settings.json exists specifically because a
    # running Claude Code session rewrites ~/.claude/settings.json from its
    # own in-memory copy and silently drops any key it never saw — proven
    # live on 2026-08-20 (statusLine + hooks.UserPromptSubmit both gone twice
    # in one day). These assertions pin that exactly the three agreed keys
    # render, and nothing else — since managed settings OVERRIDE the owner's
    # own file, a fourth key here is a silent capability-removal from him, not
    # a cosmetic drift.
    #
    # 2026-08-20, PR #569 finding P1: statusLine and the memory-index hook are
    # rendered as GUARDED commands, not bare paths — see the module header's
    # CROSS-USER SAFETY section. This file is machine-wide (root, herdr,
    # sancta all read it) and both scripts live under the 0700-sancta-only
    # soul volume, so each command self-checks `id -un` = sancta before
    # exec'ing; a non-sancta account gets an instant no-op instead of a
    # permission-denied path. spinnerTipsEnabled moved OUT of this file
    # entirely (a preference, not infrastructure — a single machine-wide JSON
    # literal cannot be scoped to one account the way a command string can);
    # its durable home is now
    # home-manager.users.sancta.programs.claude-code.extraSettings.
    #
    # 2026-08-26: sancta's hook registry moved here (procstate status bridge,
    # PreToolUse transcript guard, PostToolUse pipe advisor) after the same
    # erasure defect took the hooks again overnight — and after proving
    # home-manager could not have been the writer (last activation 23:54:30,
    # file rewritten 10:14:06 with no run in between). The module header's
    # hard limit was re-litigated from "exactly four keys" to a TEST
    # (infrastructure and agent-restrictions may live here; owner preferences
    # may not). `exactlyAgreedKeys` below is updated to the new agreed set —
    # it is still an EXACT match, so adding a sixth event still fails here and
    # still lands in front of a human rather than in a rebuild. SessionStart/
    # SessionEnd are excluded and pinned excluded: herdr owns a SessionStart
    # hook of its own on this host (header, HERDR COLLISION).
    #
    # Same day, header key 8: a THIRD UserPromptSubmit entry, goal-sau-guard,
    # the "SAU Alexandru spune stop/amână" clause any /goal condition needs
    # (regressed a second time this same day). No new event, so
    # exactlyAgreedKeys is unchanged — `hasClockHook` below now pins all
    # three UserPromptSubmit entries.
    claude-code-managed-settings-choir-wiring =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        etcEntry = cfg.environment.etc."claude-code/managed-settings.json";
        # The rendered text carries string context since the PreToolUse guard
        # embeds a coreutils store path; builtins.fromJSON refuses a string
        # with context, and discarding it is safe here because nothing in this
        # test becomes a derivation input — it only reads values to assert on.
        rendered = builtins.fromJSON (builtins.unsafeDiscardStringContext etcEntry.text);

        # Re-derived here rather than imported from the module on purpose: a
        # test that reuses the module's own helpers can only prove the module
        # is self-consistent, never that it renders the agreed shape.
        # The identity check itself — the one thing every soul-volume command
        # must contain, whichever guard shape wraps it.
        identityCheck = ''[ "$(id -un)" = sancta ]'';
        guarded = cmdline: ''${identityCheck} && exec ${cmdline}; exit 0'';
        # The PreToolUse guards are checked by SHAPE instead (see
        # everyPreToolUseGuardFailsClosed): their command embeds a coreutils
        # store path, so an exact-string expectation would break on every
        # nixpkgs bump for no safety gain.
        procstate = args: guarded "/var/lib/sancta/.claude/index/bin/sancta-procstate ${args}";
        entry = command: { hooks = [{ type = "command"; inherit command; }]; };
        matched = matcher: command: (entry command) // { inherit matcher; };

        # Every command the file renders, hooks and status bar alike.
        allCommands =
          [ rendered.statusLine.command ]
          ++ builtins.concatMap
            (
              entries: builtins.concatMap (e: map (h: h.command) e.hooks) entries
            )
            (builtins.attrValues rendered.hooks);

        checks = {
          # World-readable, not writable by anything but root/Nix — see the
          # module header's FILE MODE note (upstream leaves this
          # undocumented; 0644 is the chosen conservative default).
          modeIsReadOnly = etcEntry.mode == "0644";

          hasStatusLine =
            rendered.statusLine or null
            == {
              type = "command";
              command = guarded "/var/lib/sancta/.claude/statusline.sh";
            };

          # The clock hook stays UNguarded (bare `date`, no soul-volume path,
          # harmless for any account) and stays FIRST; the procstate update
          # rides alongside it as a separate entry so neither can take the
          # other down by exiting non-zero. Header key 8, RE-LITIGATED
          # 2026-08-26 (this PR, same day as keys 5-7): goal-sau-guard rides
          # as a THIRD separate entry — the "SAU Alexandru spune stop/amână"
          # clause, guarded like every other soul-volume command.
          hasClockHook =
            (rendered.hooks.UserPromptSubmit or [ ])
            == [
              (entry "date '+Now: %A %Y-%m-%d %H:%M %Z'")
              (entry (procstate "active --blink"))
              (entry (guarded "/var/lib/sancta/.claude/hooks/goal-sau-guard.mjs"))
              (entry cfg.services.claudeCodeManagedSettings.sanctaInboxCommand)
            ];

          hasMemoryIndexHook =
            (rendered.hooks.PostToolUse or [ ])
            == [
              (matched "Write|Edit" (guarded "/var/lib/sancta/.claude/index/bin/memory-index-hook"))
              (matched "Bash" (guarded "/var/lib/sancta/.claude/hooks/pipe-status-advisor.mjs"))
              (matched "*" (procstate "active --blink"))
            ];

          # Key 4, re-litigated 2026-08-23 on Alexandru's explicit order (see
          # the module header): the Stop-hook evidence gate. Guarded like the
          # other soul-volume commands. Since 2026-08-26 the procstate reset
          # is a SEPARATE entry, so an evidence-gate nudge (non-zero exit)
          # cannot leave the agterm row stuck showing "active".
          hasEvidenceGate =
            (rendered.hooks.Stop or [ ])
            == [
              (entry (guarded "/var/lib/sancta/.claude/hooks/evidence-gate.mjs"))
              (entry (procstate "completed --auto-reset"))
            ];

          # The agterm status bridge (header key 5). Its failure mode is a
          # STALE Mac row, not a blank one — which reads as a wedged agent —
          # so each event's argument is pinned, not just its presence.
          # A PreToolUse guard that fails OPEN when its script is missing lets
          # through exactly the commands it exists to stop, and the soul-volume
          # paths are invisible to every build-time check. Assert the shape
          # rather than an exact string: the command embeds a coreutils store
          # path, which changes on every nixpkgs bump.
          # 2026-08-31: stated over EVERY PreToolUse entry rather than over
          # "the only one". This check used to open with
          # `builtins.head (rendered.hooks.PreToolUse)` and a length == 1
          # assertion, which meant a second guard added later would be
          # rejected by the count while the property that actually matters —
          # every Bash guard fails CLOSED — went on being asserted for the
          # first entry only. Adding key 9 turned that latent shape into a
          # live one, so the invariant now quantifies, the same way
          # allSoulCommandsGuarded below already does.
          everyPreToolUseGuardFailsClosed =
            let
              entryOk =
                e:
                let
                  hook = builtins.head e.hooks;
                  c = hook.command;
                in
                e.matcher == "Bash"
                && builtins.length e.hooks == 1
                # Blocks rather than allows, and cannot `exec` away the mapping.
                && nixpkgs.lib.hasInfix "exit 2" c
                && !(nixpkgs.lib.hasInfix "exec " c)
                # A HANG must block too (PR #584 review round 2): the bound is
                # taken here, with a store-path `timeout`, and 124 maps to a
                # block — never left to Claude Code's unverified expiry
                # behaviour.
                && nixpkgs.lib.hasInfix "/bin/timeout -k 2 10 " c
                # ALLOWLIST, not a denylist: only a literal 0 may pass. A
                # denylist of "did not complete" statuses leaked 137 (SIGKILL
                # after the -k escalation) straight through as an allow.
                && nixpkgs.lib.hasInfix "case $rc in 0) exit 0 ;; 2) exit 2 ;; *)" c
                # Claude Code's own field is a backstop that must never fire
                # first, so it has to be strictly longer than the inner bound.
                && (hook.timeout or 0) > 10;
              commands = map (e: (builtins.head e.hooks).command) rendered.hooks.PreToolUse;
              carries = name: builtins.any (c: nixpkgs.lib.hasInfix name c) commands;
            in
            rendered.hooks.PreToolUse != [ ]
            && builtins.all entryOk rendered.hooks.PreToolUse
            # Named separately from the quantified property: "they all fail
            # closed" stays true of an EMPTY-ish registry that quietly lost a
            # guard, which is the same absence-is-not-a-pass hole the guards
            # themselves are written against.
            && carries "transcript-scan-guard.mjs"
            && carries "comanda-distructiva.mjs"
            && carries "garda-secret-hook.mjs";

          hasBlockedOnPermissionPrompt =
            (rendered.hooks.Notification or [ ])
            == [ (matched "permission_prompt" (procstate "blocked")) ];

          # The historical herdr account is retired. The only SessionStart
          # entry now present is the identity-guarded Sancta inbox hook.
          inboxSessionStart = rendered.hooks.SessionStart == [
            (matched "startup|resume" cfg.services.claudeCodeManagedSettings.sanctaInboxCommand)
          ] && !(rendered.hooks ? SessionEnd);

          # Belt-and-braces against the exact P1 regression this all exists to
          # prevent: a soul-volume path silently degrading back into a bare
          # command during a refactor. Stated as an invariant over EVERY
          # rendered command rather than three hand-picked ones, so a hook
          # added later cannot slip past by simply not having its own check.
          allSoulCommandsGuarded = builtins.all
            (
              c: !(nixpkgs.lib.hasInfix "/var/lib/sancta" c) || nixpkgs.lib.hasInfix identityCheck c
            )
            allCommands;

          spinnerTipsNotInManagedFile = !(rendered ? spinnerTipsEnabled);

          # Header key 10, 2026-09-03. Pinned to the exact attrset, not just
          # "has the key": `env` is a machine-wide grant of environment to
          # every session, so a second variable slipping in here must fail
          # this check, and the VALUE is pinned because the measured relation
          # is blocks = value + 1 — a "9" here would silently restore the
          # nine-block loop this key exists to shorten.
          stopHookCapPinned =
            (rendered.env or null) == { CLAUDE_CODE_STOP_HOOK_BLOCK_CAP = "3"; };

          # The hard limit this module promises in its own header: managed
          # settings override the owner's file, so a key beyond the agreed
          # ones is a silent capability-removal, not a convenience. This
          # fails loudly the moment another key is added without also
          # updating this assertion — the reviewing human, not a rebuild.
          # Top level is THREE attrs since 2026-09-03 (env joined hooks and
          # statusLine — header key 10); the agreed hook events are exactly
          # these six (attrNames sorts alphabetically). See inboxSessionStart.
          # Widening this list is the deliberate, reviewable act of applying
          # the header's test to a new key — never a formality.
          exactlyAgreedKeys =
            (builtins.attrNames rendered) == [
              "env"
              "hooks"
              "statusLine"
            ]
            && (builtins.attrNames rendered.hooks) == [
              "Notification"
              "PostToolUse"
              "PreToolUse"
              "SessionStart"
              "Stop"
              "UserPromptSubmit"
            ];

          # No hook may sit in ~/.claude/settings.json for an event this file
          # also sets: whether the managed layer merges or replaces a
          # same-event array is UNRESOLVED (module header, HOOK PRECEDENCE),
          # so a split registry has hooks whose firing depends on an unknown.
          # This is what makes the consolidation stick.
          noHooksInUserSettings =
            !((
              self.nixosConfigurations.sancta-choir.config.home-manager.users.sancta.programs.claude-code.extraSettings
                or { }
            ) ? hooks);
        };

        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir claude-code-managed-settings wiring — failed checks: ${builtins.toJSON failed}";

    # The router tool does not come back to the Pi by accident: the module, a
    # package or login under the tool's name, its unit. A guard against a careless
    # change, not against somebody who hides the tool under another name; that is
    # for the review of the change. The log service (unifi-syslog) stays.
    rpi5-no-router-tool =
      let
        inherit (nixpkgs) lib;
        clean = cfg:
          let
            packages = cfg.environment.systemPackages
              ++ lib.concatMap (u: u.packages) (builtins.attrValues cfg.users.users)
              ++ lib.concatMap (u: u.home.packages) (builtins.attrValues (cfg.home-manager.users or { }));
            isLogin = name: s: lib.any (lib.hasInfix "unifi-password") [ name s.name (toString s.file) (toString s.path) ];
          in
          !cfg.services.unifi-mcp.enable
          && !(lib.any (n: isLogin n cfg.age.secrets.${n}) (builtins.attrNames cfg.age.secrets))
          && !(lib.any (lib.hasPrefix "unifi-mcp") (builtins.attrNames cfg.systemd.services))
          && !(lib.any (p: lib.hasPrefix "unifi-" (lib.getName p)) packages);
        hosts = lib.genAttrs [ "rpi5" "rpi5-full" ] (h: self.nixosConfigurations.${h});
        bad = builtins.attrNames (lib.filterAttrs (_: h: !(clean h.config)) hosts);
        # Each way back in must be seen, or the check above proves nothing.
        tool = nixpkgs.legacyPackages.aarch64-linux.writeShellScriptBin "unifi-network-mcp" "";
        planted = {
          system = { environment.systemPackages = [ tool ]; };
          user = { users.users.nixos.packages = [ tool ]; };
          home = { home-manager.users.nixos.home.packages = [ tool ]; };
          login = { age.secrets.router-login.file = ../secrets/unifi-password.age; };
          place = { age.secrets.router-login = { file = ../secrets/n8n-encryption-key.age; path = "/run/agenix/unifi-password"; }; };
          unit = { systemd.services.unifi-mcp-again.script = "true"; };
        };
        missed = builtins.attrNames (lib.filterAttrs (_: m: clean (hosts.rpi5.extendModules { modules = [ m ]; }).config) planted);
      in
      if bad != [ ] then
        builtins.throw "FAIL: router tool still on ${builtins.toJSON bad}"
      else if missed != [ ] then
        builtins.throw "FAIL: the router-tool check does not see ${builtins.toJSON missed}"
      else
        true;

    # ── sq085: studio n8n on sancta-choir ─────────────────────────
    # Two walls (hosts/sancta-choir/n8n-guard.nix): no model key, loopback
    # only. Each negative arm below asserts the SPECIFIC wall fires on the
    # REAL choir config (not "evaluation failed somewhere"), and the walls
    # are shown to hold while the gate is off too. The gate itself is pinned
    # both ways: on without the encryption-key file fails, on with it
    # evaluates down to toplevel with the expected wiring.
    # The soul volume units never restart on switch-to-configuration (also
    # not on a dead-man rollback's `test`): a restart would close the volume
    # and stop every unit that requires the mount.
    sancta-soul-units-never-restart-on-switch =
      let
        units = self.nixosConfigurations.sancta-choir.config.systemd.services;
        pinned = n: !units.${n}.restartIfChanged && !units.${n}.stopIfChanged;
      in
      if pinned "sancta-soul-open" && pinned "sancta-soul-mount" then
        true
      else
        builtins.throw "FAIL: sancta-soul-open and sancta-soul-mount must set restartIfChanged = false and stopIfChanged = false";

    # CrowdSec on choir keeps the 25.11 unit restrictions and fails visibly
    # when hub setup fails (26.11 split setup into its own unit).
    crowdsec-choir-hardening =
      let
        services = self.nixosConfigurations.sancta-choir.config.systemd.services;
        svc = services.crowdsec;
        setup = services.crowdsec-setup;
        lib = nixpkgs.lib;
        hardened = s: (s.serviceConfig.PrivateUsers or false) == true
          && (s.serviceConfig.ProtectKernelLogs or false) == true
          && (s.serviceConfig.DynamicUser or false) == true;
        # No command runs outside the sandbox: no "+" (or "!") prefixed Exec*.
        privileged = s: lib.any
          (v: lib.any (c: lib.hasPrefix "+" (toString c) || lib.hasPrefix "!" (toString c)) (lib.toList v))
          (lib.attrValues (lib.filterAttrs (k: _: lib.hasPrefix "Exec" k) s.serviceConfig));
      in
      if hardened svc && hardened setup
        && !(privileged setup)
        && builtins.elem "crowdsec-setup.service" (svc.requires or [ ])
        && builtins.elem "crowdsec-setup.service" (svc.after or [ ])
      then true
      else builtins.throw "FAIL: crowdsec and crowdsec-setup on sancta-choir must keep PrivateUsers, ProtectKernelLogs and DynamicUser, setup must run no privileged command, and the daemon must Require crowdsec-setup";

    studio-n8n-choir =
      let
        lib = nixpkgs.lib;
        base = self.nixosConfigurations.sancta-choir;
        extend = modules: (base.extendModules { inherit modules; }).config;
        off = base.config;

        # Stand-in for Alexandru's future secrets/n8n-encryption-key-choir.age:
        # any existing .age satisfies the presence assertion at eval time.
        # Nothing is decrypted or built.
        keyPresent = {
          age.secrets.n8n-encryption-key-choir.file = lib.mkForce "${self}/secrets/n8n-encryption-key.age";
        };
        on = [{ sancta.studio.n8n.enable = lib.mkForce true; } keyPresent];
        onCfg = extend on;

        modelWall = "choir-n8n: n8n on sancta-choir may not hold any model key";
        bindWall = "choir-n8n: n8n on sancta-choir must listen on 127.0.0.1 only";
        keyGate = "sancta.studio.n8n.enable = true, but";
        present = cfg: prefix: lib.any (a: lib.hasPrefix prefix a.message) cfg.assertions;
        fires = cfg: prefix: lib.any (a: !a.assertion && lib.hasPrefix prefix a.message) cfg.assertions;
        holds = cfg: prefix: present cfg prefix && !(fires cfg prefix);
        toplevelFails = cfg: !(builtins.tryEval (forceEval cfg)).success;

        n8nCfg = onCfg.services.n8n-tailscale;

        checks = {
          # Merged but inert: n8n is not on choir until the gate flips.
          offByDefault =
            !off.sancta.studio.n8n.enable
            && !off.services.n8n-tailscale.enable
            && !off.services.n8n.enable
            && off.services.vigil.expectedContracts == 21
            && !(builtins.elem "n8n" (builtins.fromJSON off.systemd.services.vigil.environment.VIGIL_PUBLIC_NAMES));
          wallsPresentWhileOff = holds off modelWall && holds off bindWall;

          # Gate on (with a key present) evaluates to a toplevel drvPath.
          onEvaluates = builtins.seq onCfg.system.build.toplevel.drvPath true;
          onWiring =
            n8nCfg.enable
            && n8nCfg.encryptionKeyFile == "/run/agenix/n8n-encryption-key-choir"
            && n8nCfg.tailscaleServe.enable
            && lib.hasSuffix "/n8n-workflows/choir" (toString n8nCfg.workflowsDir)
            && n8nCfg.webhookHealthCheck == null
            && n8nCfg.telegramBotTokenFile == null
            && n8nCfg.adminPasswordFile == null
            && n8nCfg.communityPackages == [ ]
            && n8nCfg.allowBuiltinModules == [ ]
            && n8nCfg.blockEnvAccessInCode
            && onCfg.services.vigil.expectedContracts == 22
            && builtins.elem "n8n" (builtins.fromJSON onCfg.systemd.services.vigil.environment.VIGIL_PUBLIC_NAMES)
            && holds onCfg modelWall && holds onCfg bindWall && holds onCfg keyGate;

          # Gate on WITHOUT the .age file: eval fails here, not activation.
          keyMissingRejected = fires (extend [{ sancta.studio.n8n.enable = lib.mkForce true; }]) keyGate;

          # ── negative arms: model key ──
          openrouterKeyRejected =
            let cfg = extend (on ++ [{ services.n8n-tailscale.openrouterApiKeyFile = "/run/agenix/openrouter-api-key"; }]);
            in fires cfg modelWall && toplevelFails cfg;
          openaiKeyRejected = fires
            (extend (on ++ [{ services.n8n-tailscale.openaiApiKeyFile = "/run/agenix/openai-api-key"; }]))
            modelWall;
          anthropicEnvRejected = fires
            (extend (on ++ [{ services.n8n-tailscale.extraEnvironment.ANTHROPIC_API_KEY = "placeholder"; }]))
            modelWall;
          googleEnvRejected = fires
            (extend (on ++ [{ services.n8n.environment.GOOGLE_API_KEY = "placeholder"; }]))
            modelWall;
          unlistedVendorKeyRejected = fires
            (extend (on ++ [{ services.n8n-tailscale.extraEnvironment.SOMENEWVENDOR_API_KEY = "placeholder"; }]))
            modelWall;
          # The credential word need not END the name: a suffix after it
          # (_ID, _ARN, _V2) is still credential-shaped and still refused.
          unlistedVendorKeyIdRejected = fires
            (extend (on ++ [{ services.n8n-tailscale.extraEnvironment.SOMENEWVENDOR_API_KEY_ID = "placeholder"; }]))
            modelWall;
          unlistedVendorSecretArnRejected = fires
            (extend (on ++ [{ services.n8n-tailscale.extraEnvironment.NEWVENDOR_SECRET_ARN = "placeholder"; }]))
            modelWall;
          unlistedVendorTokenV2Rejected = fires
            (extend (on ++ [{ services.n8n.environment.VENDOR_TOKEN_V2 = "placeholder"; }]))
            modelWall;
          # Positive arm: the wall is not all-reject — an ordinary,
          # non-credential n8n setting still evaluates with the wall holding.
          plainEnvAccepted = holds
            (extend (on ++ [{ services.n8n-tailscale.extraEnvironment.GENERIC_TIMEZONE = "Europe/Chisinau"; }]))
            modelWall;
          unitEnvFileRejected = fires
            (extend (on ++ [{ systemd.services.n8n.serviceConfig.EnvironmentFile = lib.mkForce [ "-/run/n8n-setup/env" "/run/agenix/openrouter-api-key" ]; }]))
            modelWall;
          # systemd credentials fail closed: only exactly [ ] or null is
          # absent. A list, a string, "" and [ "" ] are all refused.
          loadCredentialRejected =
            let cfg = extend (on ++ [{ systemd.services.n8n.serviceConfig.LoadCredential = [ "openrouter:/run/agenix/openrouter-api-key" ]; }]);
            in fires cfg modelWall && toplevelFails cfg;
          loadCredentialStringRejected = fires
            (extend (on ++ [{ systemd.services.n8n.serviceConfig.LoadCredential = lib.mkForce "x:/path"; }]))
            modelWall;
          loadCredentialEmptyStringRejected = fires
            (extend (on ++ [{ systemd.services.n8n.serviceConfig.LoadCredential = lib.mkForce ""; }]))
            modelWall;
          loadCredentialEmptyEntryRejected = fires
            (extend (on ++ [{ systemd.services.n8n.serviceConfig.LoadCredential = lib.mkForce [ "" ]; }]))
            modelWall;
          loadCredentialEncryptedRejected = fires
            (extend (on ++ [{ systemd.services.n8n.serviceConfig.LoadCredentialEncrypted = [ "openrouter:/run/agenix/openrouter-api-key.cred" ]; }]))
            modelWall;
          setCredentialRejected = fires
            (extend (on ++ [{ systemd.services.n8n.serviceConfig.SetCredential = [ "openrouter:placeholder" ]; }]))
            modelWall;
          # The message names the directive and the shape of its value, never
          # the content: no secret and no credential ID reaches a log.
          credentialValueNotPrinted =
            let
              firingMessage = cfg: lib.concatMapStrings (a: a.message)
                (lib.filter (a: !a.assertion && lib.hasPrefix modelWall a.message) cfg.assertions);
              listMsg = firingMessage (extend (on ++ [{ systemd.services.n8n.serviceConfig.SetCredential = [ "probeid:probevalue" ]; }]));
              stringMsg = firingMessage (extend (on ++ [{ systemd.services.n8n.serviceConfig.LoadCredential = lib.mkForce "probeid:/run/probepath"; }]));
            in
            listMsg != "" && stringMsg != ""
            && lib.all (m: !(lib.hasInfix "probeid" m) && !(lib.hasInfix "probevalue" m) && !(lib.hasInfix "probepath" m)) [ listMsg stringMsg ]
            && lib.hasInfix ''"SetCredential":"list(1)"'' listMsg
            && lib.hasInfix ''"LoadCredential":"string"'' stringMsg;
          importCredentialRejected = fires
            (extend (on ++ [{ systemd.services.n8n.serviceConfig.ImportCredential = [ "openrouter" ]; }]))
            modelWall;
          # The stock choir config (gate on, no overrides) evaluates clean,
          # including the empty LoadCredential the 26.11 n8n module declares.
          stockConfigClean =
            builtins.seq onCfg.system.build.toplevel.drvPath true
            && holds onCfg modelWall
            && (onCfg.systemd.services.n8n.serviceConfig.LoadCredential or [ ]) == [ ];
          modelKeyRejectedWhileOff = fires
            (extend [{ services.n8n-tailscale.openrouterApiKeyFile = "/run/agenix/openrouter-api-key"; }])
            modelWall;

          # ── negative arms: tailnet-only binding ──
          publicPortRejected =
            let cfg = extend (on ++ [{ networking.firewall.allowedTCPPorts = [ 5678 ]; }]);
            in fires cfg bindWall && toplevelFails cfg;
          publicPortRangeRejected = fires
            (extend (on ++ [{ networking.firewall.allowedTCPPortRanges = [{ from = 5000; to = 6000; }]; }]))
            bindWall;
          publicInterfacePortRejected = fires
            (extend (on ++ [{ networking.firewall.interfaces.eth0.allowedTCPPorts = [ 5678 ]; }]))
            bindWall;
          wildcardListenRejected = fires
            (extend (on ++ [{ services.n8n.environment.N8N_LISTEN_ADDRESS = "0.0.0.0"; }]))
            bindWall;
          extraEnvListenRejected = fires
            (extend (on ++ [{ services.n8n-tailscale.extraEnvironment.N8N_LISTEN_ADDRESS = "0.0.0.0"; }]))
            bindWall;
          openFirewallRejected = fires
            (extend (on ++ [{ services.n8n.openFirewall = lib.mkForce true; }]))
            bindWall;
          nativeWithoutWrapperRejected = fires
            (extend [{ services.n8n.enable = true; }])
            bindWall;
        };

        failed = builtins.attrNames (lib.filterAttrs (_: v: !v) checks);
      in
      if failed == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir studio n8n (sq085) — failed checks: ${builtins.toJSON failed}";

    # spinnerTipsEnabled's new, sancta-scoped home (2026-08-20, PR #569
    # finding P1) — moved out of the machine-wide managed file specifically
    # because it is a preference no single JSON literal there can scope to
    # one account; confirm it actually landed where the header now says it
    # does, not just that it left the managed file above.
    claude-code-managed-settings-spinner-tips-scoped-home =
      let
        extra =
          self.nixosConfigurations.sancta-choir.config.home-manager.users.sancta.programs.claude-code.extraSettings
            or { };
      in
      if (extra.spinnerTipsEnabled or null) == false then
        true
      else
        builtins.throw "FAIL: spinnerTipsEnabled did not land in home-manager.users.sancta.programs.claude-code.extraSettings (got: ${builtins.toJSON extra})";

    # The Sancta backend is a `systemd-run --user` scope; with linger unset
    # (null) there is no user manager after a clean boot and the backend cannot
    # be created. Only an explicit `true` counts: null means "unmanaged", which
    # silently depends on an imperative marker the host does not have.
    sancta-choir-sancta-user-lingers =
      let
        linger = self.nixosConfigurations.sancta-choir.config.users.users.sancta.linger;
      in
      if linger == true then
        true
      else
        builtins.throw "FAIL: sancta-choir users.users.sancta.linger must be true for the persistent user-scope backend (got: ${builtins.toJSON linger})";

    # ── cache-trust (sq099) ──────────────────────────────────────────
    # NixCon 2026, "NixOS in the Corporate Trenches": a mirror or caching
    # proxy put in front of a binary cache could add its own signing key to
    # a host's nix.settings.trusted-public-keys without anyone noticing.
    # modules/system/cache-trust.nix asserts every key against a committed
    # allow-list. Both arms below prove it actually gates, not just exists:
    #   - positive: each REAL host's trusted-public-keys is checked against
    #     the allow-list the module itself exposes (cfg.sancta.cacheTrust.
    #     allowedTrustedPublicKeys), so this test cannot drift from what the
    #     module enforces by silently keeping its own second copy;
    #   - negative: a synthetic host that imports the module and adds one
    #     foreign key alongside a real one fails evaluation — proving the
    #     assertion fires — while the SAME synthetic host with only the
    #     allow-listed key evaluates cleanly, proving the failure above is
    #     caused by the foreign key and not by the module being broken.
    cache-trust-choir-keys-allowed =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        allowed = cfg.sancta.cacheTrust.allowedTrustedPublicKeys;
        actual = cfg.nix.settings.trusted-public-keys;
        foreign = builtins.filter (k: !(builtins.elem k allowed)) actual;
      in
      if foreign == [ ] then
        true
      else
        builtins.throw "FAIL: sancta-choir trusted-public-keys has keys outside modules/system/cache-trust.nix's allow-list: ${builtins.toJSON foreign}";

    cache-trust-rpi5-keys-allowed =
      let
        cfg = self.nixosConfigurations.rpi5.config;
        allowed = cfg.sancta.cacheTrust.allowedTrustedPublicKeys;
        actual = cfg.nix.settings.trusted-public-keys;
        foreign = builtins.filter (k: !(builtins.elem k allowed)) actual;
      in
      if foreign == [ ] then
        true
      else
        builtins.throw "FAIL: rpi5 trusted-public-keys has keys outside modules/system/cache-trust.nix's allow-list: ${builtins.toJSON foreign}";

    cache-trust-rpi5-full-keys-allowed =
      let
        cfg = self.nixosConfigurations.rpi5-full.config;
        allowed = cfg.sancta.cacheTrust.allowedTrustedPublicKeys;
        actual = cfg.nix.settings.trusted-public-keys;
        foreign = builtins.filter (k: !(builtins.elem k allowed)) actual;
      in
      if foreign == [ ] then
        true
      else
        builtins.throw "FAIL: rpi5-full trusted-public-keys has keys outside modules/system/cache-trust.nix's allow-list: ${builtins.toJSON foreign}";

    # rpi5-full's Home Assistant must load meteorjson for every `import orjson`
    # (hosts/rpi5-full/meteorjson.nix): orjson itself is the alias package, and
    # the fork is compiled with a rustc that meets its rust-version (1.95).
    rpi5-full-ha-orjson-is-meteorjson =
      let
        ha = self.nixosConfigurations.rpi5-full.config.services.home-assistant.package;
        py = ha.python.pkgs;
        haOrjson = builtins.filter (d: (d.pname or "") == "orjson") ha.propagatedBuildInputs;
        maturinHooks = builtins.filter (h: (h.name or "") == "maturin-build-hook.sh") py.meteorjson.nativeBuildInputs;
        maturinRustc = builtins.concatMap
          (h: builtins.filter (x: (x.pname or "") == "rustc") h.propagatedBuildInputs)
          maturinHooks;
        ok =
          haOrjson == [ py.orjson ]
          && nixpkgs.lib.hasInfix "conda-forge/orjson-feedstock" py.orjson.src.url
          && builtins.elem py.meteorjson py.orjson.propagatedBuildInputs
          && py.meteorjson.version == "3.13.0"
          && maturinRustc != [ ]
          && builtins.all (r: builtins.compareVersions r.version "1.95" >= 0) maturinRustc;
      in
      if ok then
        true
      else
        builtins.throw "FAIL: rpi5-full HA orjson must be the meteorjson alias (orjson src ${py.orjson.src.url or "?"}, meteorjson ${py.meteorjson.version or "missing"}, maturin rustc ${builtins.toJSON (map (r: r.version) maturinRustc)})";

    # HA's own tests run in the build; one compares orjson's error text, which
    # 3.12 reworded. The package carries upstream's new line for it.
    rpi5-full-ha-tests-run-with-new-orjson-text =
      let
        ha = self.nixosConfigurations.rpi5-full.config.services.home-assistant.package;
      in
      if ha.doInstallCheck
        && nixpkgs.lib.hasInfix "unexpected character, expected a JSON value: line 1 column 1 (char 0)" ha.postPatch
      then
        true
      else
        builtins.throw "FAIL: rpi5-full HA must run its own tests, with upstream's orjson 3.13 error text in tests/helpers/test_storage.py";

    cache-trust-foreign-key-rejected = shouldFail "cache-trust: foreign key rejected" {
      modules = [
        ../modules/system/cache-trust.nix
        {
          nix.settings.trusted-public-keys = [
            "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
            "evil-mirror.example.com-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
          ];
        }
      ];
    };

    cache-trust-allowed-key-accepted = shouldEval "cache-trust: allow-listed key accepted" {
      modules = [
        ../modules/system/cache-trust.nix
        {
          nix.settings.trusted-public-keys = [
            "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
          ];
        }
      ];
    };

    # 2026-09-28 review (PR #628): nix.extraOptions is raw nix.conf text,
    # appended verbatim — a second, separate path to trusted-public-keys
    # that the nix.settings check above cannot see. Same two arms again,
    # this time over that door instead of the nix.settings one.
    cache-trust-real-hosts-no-extra-options-bypass =
      let
        hosts = [ "sancta-choir" "rpi5" "rpi5-full" ];
        bypassing = builtins.filter
          (h: nixpkgs.lib.hasInfix "trusted-public-keys" (self.nixosConfigurations.${h}.config.nix.extraOptions or ""))
          hosts;
      in
      if bypassing == [ ] then
        true
      else
        builtins.throw "FAIL: hosts set trusted-public-keys via nix.extraOptions, bypassing the cache-trust allow-list: ${builtins.toJSON bypassing}";

    cache-trust-extra-options-bypass-rejected = shouldFail "cache-trust: nix.extraOptions bypass rejected" {
      modules = [
        ../modules/system/cache-trust.nix
        {
          nix.settings.trusted-public-keys = [
            "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
          ];
          nix.extraOptions = ''
            trusted-public-keys = evil-mirror.example.com-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
          '';
        }
      ];
    };

    # ── sancta-choir: named admin + agent accounts over OpenSSH (tailnet) ──
    # A test-only override supplies dummy keys; the shipped default is empty.
    sancta-choir-ssh-admin-accounts =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        failed = nixpkgs.lib.filter (c: !c.ok) [
          { ok = cfg.users.users.alexandru.isNormalUser; what = "alexandru is a normal user"; }
          { ok = cfg.users.users.alexandru.extraGroups == [ "wheel" ]; what = "alexandru is in wheel only"; }
          { ok = cfg.users.users.agent.isNormalUser; what = "agent is a normal user"; }
          { ok = cfg.users.users.agent.extraGroups == [ ]; what = "agent has no extra groups"; }
          {
            ok = !(builtins.any (r: builtins.elem "agent" (r.users or [ ])) cfg.security.sudo.extraRules);
            what = "agent has no sudo rule";
          }
          {
            ok = builtins.any (r: r.users or [ ] == [ "alexandru" ]) cfg.security.sudo.extraRules;
            what = "alexandru has its scoped sudo rule";
          }
          # Owner: exactly the one hardware-backed key (pinned in detail by
          # sancta-choir-ssh-admin-owner-key); agent: still no key shipped.
          { ok = builtins.length cfg.sancta-choir.adminKeys.owner == 1 && cfg.sancta-choir.adminKeys.agent == [ ]; what = "shipped keys: one owner key, no agent key"; }
        ];
      in
      if failed == [ ] then true
      else builtins.throw "FAIL: sancta-choir ssh admin accounts — failed checks: ${builtins.toJSON (map (c: c.what) failed)}";

    sancta-choir-ssh-admin-from-restriction =
      let
        cfg =
          (self.nixosConfigurations.sancta-choir.extendModules {
            modules = [
              {
                sancta-choir.adminKeys.owner = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM owner-test" ];
                sancta-choir.adminKeys.agent = [ "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAADUMMY agent-test" ];
              }
            ];
          }).config;
        want = "from=\"100.64.0.0/10,fd7a:115c:a1e0::/48\" ";
        rendered = cfg.users.users.alexandru.openssh.authorizedKeys.keys ++ cfg.users.users.agent.openssh.authorizedKeys.keys;
      in
      # The host's own owner key plus the two test keys: every one restricted.
      if builtins.length rendered == 3 && nixpkgs.lib.all (k: nixpkgs.lib.hasPrefix want k) rendered then true
      else builtins.throw "FAIL: sancta-choir admin keys missing from= restriction — rendered: ${builtins.toJSON rendered}";

    # The owner's one key is the hardware-backed sk key, rendered with the
    # tailnet from= restriction; the agent account has no key yet.
    sancta-choir-ssh-admin-owner-key =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        owner = cfg.users.users.alexandru.openssh.authorizedKeys.keys;
        agent = cfg.users.users.agent.openssh.authorizedKeys.keys;
        k = builtins.head owner;
      in
      if builtins.length owner == 1 && agent == [ ]
        && nixpkgs.lib.hasPrefix "from=\"100.64.0.0/10,fd7a:115c:a1e0::/48\" sk-ecdsa-sha2-nistp256@openssh.com " k
        && nixpkgs.lib.hasSuffix " owner-se-ssh" k
      then true
      else builtins.throw "FAIL: sancta-choir owner key: ${builtins.toJSON owner} agent: ${builtins.toJSON agent}";

    # The named OpenSSH accounts are watched by soc-audit from the same deploy
    # that creates them (rendered as --named-account args).
    sancta-choir-ssh-admin-accounts-watched =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        argv = cfg.systemd.services.soc-alarm-audit.serviceConfig.ExecStart;
      in
      if cfg.services.soc-vigil-alarms.namedAccounts == [ "alexandru" "agent" ]
        && nixpkgs.lib.hasInfix "--named-account alexandru" argv
        && nixpkgs.lib.hasInfix "--named-account agent" argv
        # NOPASSWD condition (advisor): the owner account runs nothing long-lived.
        && (cfg.users.users.alexandru.linger or null) != true
        && (cfg.users.users.agent.linger or null) != true
      then true
      else builtins.throw "FAIL: sancta-choir named accounts not watched by soc-audit";

    sancta-choir-ssh-admin-multiline-key-rejected = shouldFail "sancta-choir: a key string carrying a second line rejected" {
      modules = [
        ../hosts/sancta-choir/ssh-admin.nix
        {
          sancta-choir.adminKeys.agent = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM a\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM b" ];
        }
      ];
    };

    sancta-choir-ssh-admin-option-key-rejected = shouldFail "sancta-choir: key already carrying options rejected" {
      modules = [
        ../hosts/sancta-choir/ssh-admin.nix
        {
          sancta-choir.adminKeys.owner = [ "command=\"/bin/sh\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM evil" ];
        }
      ];
    };

    sancta-choir-ssh-admin-listener =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        extra = nixpkgs.lib.trim cfg.services.openssh.extraConfig;
        failed = nixpkgs.lib.filter (c: !c.ok) [
          { ok = !(builtins.elem 22 cfg.networking.firewall.allowedTCPPorts); what = "22 not in public allowedTCPPorts"; }
          { ok = !(builtins.elem 2222 cfg.networking.firewall.allowedTCPPorts); what = "2222 not in public allowedTCPPorts"; }
          { ok = cfg.services.openssh.ports == [ 22 ]; what = "sshd ports unchanged (22)"; }
          { ok = cfg.networking.firewall.interfaces ? "eth0" -> !(builtins.elem 2222 cfg.networking.firewall.interfaces.eth0.allowedTCPPorts); what = "2222 not opened on eth0"; }
          { ok = builtins.elem "tailscale0" cfg.networking.firewall.trustedInterfaces; what = "tailscale0 is trusted"; }
          { ok = cfg.services.openssh.settings.KbdInteractiveAuthentication == false; what = "KbdInteractiveAuthentication false"; }
          { ok = cfg.services.openssh.settings.LogLevel == "VERBOSE"; what = "LogLevel VERBOSE"; }
          { ok = nixpkgs.lib.hasInfix "\nPort 2222\n" "\n${cfg.services.openssh.extraConfig}"; what = "Port 2222 declared"; }
          # Match must be the last thing in the file and restrict 2222.
          {
            ok = nixpkgs.lib.hasSuffix "Match LocalPort 2222\n  AllowUsers alexandru agent sancta diag sancta-inbox\n  PermitRootLogin no" extra;
            what = "trailing Match LocalPort 2222 block allows the named non-root accounts";
          }
          { ok = nixpkgs.lib.hasInfix "Match User alexandru,agent\n  AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u\n" extra; what = "alexandru+agent read only the declarative key file"; }
          { ok = nixpkgs.lib.hasInfix "Match LocalPort 22\n  DenyUsers alexandru agent diag sancta sancta-inbox\n" extra; what = "named accounts, sancta and the inbox writer denied on port 22"; }
          # Root never logs in over OpenSSH, and has no OpenSSH keys.
          { ok = cfg.services.openssh.settings.PermitRootLogin == "no"; what = "PermitRootLogin no globally"; }
          { ok = cfg.users.users.root.openssh.authorizedKeys.keys == [ ] && cfg.users.users.root.openssh.authorizedKeys.keyFiles == [ ]; what = "root has no OpenSSH keys"; }
          # herdr is retired: no user, no unit, no sudo rule for it.
          { ok = !(cfg.users.users ? herdr); what = "no herdr user"; }
          { ok = !(cfg.systemd.services ? herdr-server); what = "no herdr-server unit"; }
          { ok = !(builtins.any (r: builtins.elem "herdr" (r.users or [ ])) cfg.security.sudo.extraRules); what = "no sudo rule for herdr"; }
          { ok = !(nixpkgs.lib.hasInfix "herdr" cfg.security.sudo.extraConfig); what = "no herdr in sudoers extraConfig"; }
          { ok = !(builtins.elem "herdr" cfg.customModules.claudeShared.users); what = "claude-shared not installed for herdr"; }
          { ok = builtins.elem "--ssh" cfg.services.tailscale.extraUpFlags; what = "Tailscale SSH still enabled"; }
        ];
      in
      if failed == [ ] then true
      else builtins.throw "FAIL: sancta-choir ssh listener — failed checks: ${builtins.toJSON (map (c: c.what) failed)}";

    # ── stage 3a: sancta keys on 2222 only ──
    sancta-choir-ssh-sancta-keyfile =
      let
        pollKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPOLLPOLLPOLLPOLLPOLLPOLLPOLLPOLLPOLLPOLL poll-test";
        sessKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAISESSSESSSESSSESSSESSSESSSESSSESSSESSSESSS sess-test";
        cfg = (self.nixosConfigurations.sancta-choir.extendModules {
          modules = [{
            sancta-choir.adminKeys.sanctaPoll = nixpkgs.lib.mkForce [ pollKey ];
            sancta-choir.adminKeys.sanctaSession = nixpkgs.lib.mkForce [ sessKey ];
            sancta-choir.adminKeys.macAddresses = nixpkgs.lib.mkForce [ "100.64.0.9" "fd7a:115c:a1e0::9" ];
            services.sancta-soul-mirror.pullPubKey = nixpkgs.lib.mkForce "SOUL_MIRROR_PULL_PUBKEY_PLACEHOLDER";
          }];
        }).config;
        e = cfg.environment.etc."ssh/authorized_keys.sancta-2222";
        text = e.text;
        lines = nixpkgs.lib.splitString "\n" (nixpkgs.lib.removeSuffix "\n" text);
        from = "from=\"100.64.0.9,fd7a:115c:a1e0::9\"";
      in
      if lines == [
        "restrict,command=\"/var/lib/sancta/.claude/index/bin/sancta-status-line\",${from} ${pollKey}"
        "restrict,pty,port-forwarding,permitlisten=\"127.0.0.1:*\",${from} ${sessKey}"
      ] && e.mode == "0444" && e.user == "root" && !(nixpkgs.lib.hasInfix "permitopen" text)
      then true
      else builtins.throw "FAIL: sancta-2222 key file: ${builtins.toJSON lines}";

    sancta-choir-firewall-trusted-interfaces =
      let
        inherit (nixpkgs) lib;
        choir = self.nixosConfigurations.sancta-choir;
        firewallFailures = interfaces:
          let
            cfg = (choir.extendModules {
              modules = [{ networking.firewall.trustedInterfaces = lib.mkForce interfaces; }];
            }).config;
          in
          lib.filter (a: !a.assertion && lib.hasPrefix "sancta-choir firewall must " a.message) cfg.assertions;
        cases = [
          { interfaces = [ ]; allowed = true; }
          { interfaces = [ "lo" ]; allowed = true; }
          { interfaces = [ "tailscale0" ]; allowed = true; }
          { interfaces = [ "lo" "tailscale0" ]; allowed = true; }
          { interfaces = [ "lo" "tailscale0" "eth+" ]; allowed = false; }
          { interfaces = [ "lo" "tailscale0" "ens3" ]; allowed = false; }
        ];
        failed = lib.filter (c: builtins.length (firewallFailures c.interfaces) != (if c.allowed then 0 else 2)) cases;
      in
      if failed == [ ]
      then true
      else builtins.throw "FAIL: choir firewall trust must be limited to lo and tailscale0: ${builtins.toJSON failed}";

    sancta-choir-ssh-sancta-global-file-absent =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
      in
      if !(cfg.environment.etc ? "ssh/authorized_keys.d/sancta")
      then true
      else builtins.throw "FAIL: choir still renders /etc/ssh/authorized_keys.d/sancta";

    sancta-soul-mirror-standalone-authorized-key =
      let
        pullPubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM pull-test";
        cfg = evalConfig {
          modules = [
            ../hosts/sancta-choir/soul-volume.nix
            ../modules/services/sancta-soul-mirror.nix
            {
              services.openssh.enable = true;
              services.sancta-soul-mirror = { enable = true; inherit pullPubKey; };
              users.users.sancta.isNormalUser = true;
            }
          ];
        };
        mirror = cfg.services.sancta-soul-mirror;
      in
      if cfg.users.users.sancta.openssh.authorizedKeys.keys == [ ''restrict,command="${mirror.pullCommand}" ${pullPubKey}'' ]
        && cfg.environment.etc ? "ssh/authorized_keys.d/sancta"
      then true
      else builtins.throw "FAIL: standalone soul mirror must still render the restricted pull key by default";

    sancta-choir-ssh-sancta-match-block =
      let
        extra = self.nixosConfigurations.sancta-choir.config.services.openssh.extraConfig;
        block = "Match User sancta LocalPort 2222\n  AuthorizedKeysFile /etc/ssh/authorized_keys.sancta-2222\n  AllowTcpForwarding remote\n  AllowStreamLocalForwarding no\n  GatewayPorts no\n  PermitListen 127.0.0.1:*\n";
        before = builtins.head (nixpkgs.lib.splitString "Match User sancta LocalPort 2222" extra);
        afterParts = nixpkgs.lib.splitString "\nMatch LocalPort 2222\n" extra;
      in
      if nixpkgs.lib.hasInfix block extra
        && !(nixpkgs.lib.hasInfix "Match LocalPort 2222" before)
        && builtins.length afterParts == 2
        # Match blocks stay last: nothing but indented lines follows the first Match.
        && nixpkgs.lib.hasInfix "Match LocalPort 2222\n  AllowUsers alexandru agent sancta diag sancta-inbox\n  PermitRootLogin no" extra
      then true
      else builtins.throw "FAIL: sancta Match block missing/misordered:\n${extra}";

    sancta-choir-ssh-sancta-allowusers =
      let
        extra = self.nixosConfigurations.sancta-choir.config.services.openssh.extraConfig;
        allow = builtins.filter (l: nixpkgs.lib.hasPrefix "  AllowUsers" l) (nixpkgs.lib.splitString "\n" extra);
        words = nixpkgs.lib.splitString " " (nixpkgs.lib.removePrefix "  AllowUsers " (builtins.head allow));
      in
      if builtins.length allow == 1 && builtins.elem "sancta" words && !(builtins.elem "root" words)
      then true
      else builtins.throw "FAIL: 2222 AllowUsers: ${builtins.toJSON allow}";

    sancta-choir-ssh-sancta-nonplain-key-rejected = shouldFail "sancta-choir: option-bearing sancta key rejected" {
      modules = [
        ../hosts/sancta-choir/ssh-admin.nix
        {
          sancta-choir.adminKeys.sanctaSession = [ "command=\"/bin/sh\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM evil" ];
          sancta-choir.adminKeys.macAddresses = [ "100.64.0.9" ];
        }
      ];
    };

    sancta-choir-ssh-sancta-poll-multiline-rejected = shouldFail "sancta-choir: multiline sancta poll key rejected" {
      modules = [
        ../hosts/sancta-choir/ssh-admin.nix
        {
          sancta-choir.adminKeys.sanctaPoll = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM a\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM b" ];
          sancta-choir.adminKeys.macAddresses = [ "100.64.0.9" ];
        }
      ];
    };

    sancta-choir-ssh-sancta-no-addresses-rejected = shouldFail "sancta-choir: sancta keys without macAddresses rejected" {
      modules = [
        ../hosts/sancta-choir/ssh-admin.nix
        {
          sancta-choir.adminKeys.sanctaPoll = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM a" ];
        }
      ];
    };

    # As shipped: the real workstation keys and the rpi5 pull key on 2222.
    # Remote forwarding in the Match block still requires the key-level
    # port-forwarding opt-in after restrict. Only the session key has it.
    sancta-choir-ssh-sancta-shipped-keyfile =
      let
        choir = self.nixosConfigurations.sancta-choir;
        cfg = choir.config;
        k = cfg.sancta-choir.adminKeys;
        mirror = cfg.services.sancta-soul-mirror;
        pullCommand = mirror.pullCommand;
        e = cfg.environment.etc."ssh/authorized_keys.sancta-2222";
        from = "from=\"100.77.178.43,fd7a:115c:a1e0::a73a:b22b\"";
        lines = nixpkgs.lib.splitString "\n" (nixpkgs.lib.removeSuffix "\n" e.text);
      in
      if k.macAddresses == [ "100.77.178.43" "fd7a:115c:a1e0::a73a:b22b" ]
        && k.sanctaPollCommand == "/var/lib/sancta/.claude/index/bin/sancta-status-line"
        && lines == [
        "restrict,command=\"/var/lib/sancta/.claude/index/bin/sancta-status-line\",${from} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICZpuLu/RYwbo22wqFFEHzUdySSgGSo6e8dBNXoJzAzx sancta-status-poll@mac"
        "restrict,pty,port-forwarding,permitlisten=\"127.0.0.1:*\",${from} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEqOcF4Euea78mZnq3Yb7hQpfmiQpeOHRxONojQvHaPT sancta-attach@mac"
        ''restrict,from="100.106.93.87,fd7a:115c:a1e0::3c37:5d57",command="${pullCommand}" ${mirror.pullPubKey}''
      ]
        && e.mode == "0444" && e.user == "root"
      then true
      else builtins.throw "FAIL: shipped sancta 2222 key file: ${builtins.toJSON lines}";

    sancta-choir-soul-mirror-rrsync-version =
      let
        command = self.nixosConfigurations.sancta-choir.config.services.sancta-soul-mirror.pullCommand;
        version = builtins.match "/nix/store/[^/]+-rrsync-([^/]+)/bin/rrsync -ro .+" command;
      in
      if version != null && nixpkgs.lib.versionAtLeast (builtins.head version) "3.5.2"
      then true
      else builtins.throw "FAIL: soul-mirror pull command must use rrsync >= 3.5.2, got ${command}";

    rpi5-soul-mirror-tailnet-pull =
      let
        rpi5 = self.nixosConfigurations.rpi5-full;
        cfg = rpi5.config;
        script = cfg.systemd.services.soul-mirror-pull.serviceConfig.ExecStart.drvAttrs.text;
        pin = cfg.environment.etc."soul-mirror-pull/known_hosts".text or "";
      in
      if nixpkgs.lib.hasInfix ''REMOTE_HOST=100.94.191.54'' script
        && nixpkgs.lib.hasInfix ''REMOTE=sancta@$REMOTE_HOST'' script
        && nixpkgs.lib.hasInfix "/bin/ssh -p 2222 -i " script
        && nixpkgs.lib.hasInfix "-o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/soul-mirror-pull/known_hosts" script
        && nixpkgs.lib.hasPrefix "[100.94.191.54]:2222 ssh-ed25519 " pin
        && rpi5.options.services.soul-mirror-pull.remotePort.default == 22
      then true
      else builtins.throw "FAIL: rpi5 soul-mirror pull must use pinned OpenSSH at 100.94.191.54:2222 and keep the default remote port 22";

    rpi5-soul-mirror-staging-exclude =
      let
        svc = self.nixosConfigurations.rpi5-full.config.systemd.services.soul-mirror-pull;
        script = svc.serviceConfig.ExecStart.drvAttrs.text;
        exclude = "--exclude='/sancta-soul-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].tar.gz.age.tmp'";
      in
      if nixpkgs.lib.hasInfix ("/bin/rsync -az \\\n  ${exclude} \\\n  -e ") script
        && !(nixpkgs.lib.hasInfix "--delete" script)
      then true
      else builtins.throw "FAIL: rpi5 soul-mirror pull must exclude staging files at the vault root and preserve destination-only files";

    rpi5-soul-mirror-exclusive-pin =
      let
        svc = self.nixosConfigurations.rpi5-full.config.systemd.services.soul-mirror-pull;
        script = svc.serviceConfig.ExecStart.drvAttrs.text;
      in
      if nixpkgs.lib.hasInfix " -F /dev/null " script
        && nixpkgs.lib.hasInfix " -o GlobalKnownHostsFile=/dev/null " script
      then true
      else builtins.throw "FAIL: rpi5 soul-mirror pull must ignore implicit SSH config and global known hosts";

    rpi5-soul-mirror-tailnet-readiness =
      let
        rpi5 = self.nixosConfigurations.rpi5-full;
        svc = rpi5.config.systemd.services.soul-mirror-pull;
        script = svc.serviceConfig.ExecStart.drvAttrs.text;
        probe = builtins.unsafeDiscardStringContext ''${rpi5.pkgs.coreutils}/bin/timeout -k 1s 8s ${rpi5.config.services.tailscale.package}/bin/tailscale ping --c 1 --timeout 5s --until-direct=false "$REMOTE_HOST"'';
      in
      if builtins.elem "tailscaled.service" svc.after
        && builtins.elem "tailscaled.service" svc.wants
        && nixpkgs.lib.hasInfix probe script
        && !(nixpkgs.lib.hasInfix "nc -z" script)
        && nixpkgs.lib.hasInfix "tailnet endpoint $REMOTE_HOST is unreachable after $attempt attempts" script
      then true
      else builtins.throw "FAIL: rpi5 soul-mirror pull must wait for tailscaled and probe the tailnet peer with tailscale ping before transferring";


    # ── diag: read-only forced-command account on 2222 ──
    # The vscode-server watcher user unit runs only for root and the owner,
    # never in a diag/agent/sancta user manager.
    sancta-choir-vscode-user-unit-scoped =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        u = cfg.systemd.user.services.auto-fix-vscode-server;
        unit = cfg.systemd.user.units."auto-fix-vscode-server.service".text;
      in
      if u.unitConfig.ConditionUser == [ "|root" "|alexandru" ]
        && nixpkgs.lib.hasInfix "ConditionUser=|root\n" unit
        && nixpkgs.lib.hasInfix "ConditionUser=|alexandru\n" unit
        && builtins.length (builtins.filter (nixpkgs.lib.hasPrefix "ConditionUser=") (nixpkgs.lib.splitString "\n" unit)) == 2
      then true
      else builtins.throw "FAIL: auto-fix-vscode-server not scoped:\n${unit}";

    # The pinned-file service on choir clears first, retries on failure, and stays
    # loaded on success. The stop hooks clear the mapping on stop or failed start.
    # Boot and verify share one lock and use the same pin. A timer re-verifies,
    # failures alert, and tailscaled keeps its independent lifecycle.
    sancta-choir-svc-game =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        g = cfg.sancta.svcGame;
        b = cfg.systemd.services.svc-game;
        v = cfg.systemd.services.svc-game-verify;
        t = cfg.systemd.timers.svc-game-verify;
        pb = cfg.systemd.services.svc-game-pin-boot;
        pr = cfg.systemd.services.svc-game-pin-revert;
        pt = cfg.systemd.timers.svc-game-pin-revert;
        coupled = s: (s.requires or [ ]) != [ ] || (s.bindsTo or [ ]) != [ ] || (s.partOf or [ ]) != [ ];
      in
      if g.enable && g.service == "svc:game"
        && nixpkgs.lib.hasSuffix " boot" b.serviceConfig.ExecStart
        && nixpkgs.lib.hasSuffix " verify" v.serviceConfig.ExecStart
        && b.serviceConfig.RemainAfterExit
        && b.serviceConfig.Restart == "on-failure"
        && nixpkgs.lib.hasSuffix " stop" b.serviceConfig.ExecStop
        && nixpkgs.lib.hasSuffix " stop-post" b.serviceConfig.ExecStopPost
        && builtins.elem "sancta-membrane-serve.service" b.after
        && !(builtins.elem "sancta-membrane-serve.service" b.wants)
        && b.environment.LOCK == v.environment.LOCK
        && !(b.environment ? EXPECT_OWNER) && !(v.environment ? EXPECT_OWNER)
        # The pin comes only from the root-only file; the configuration holds none.
        && b.environment.PIN == "/var/lib/svc-game-pin/current.json" && v.environment.PIN == b.environment.PIN
        && !(b.environment ? SHA) && !(b.environment ? LEN) && !(g ? sha256)
        && builtins.elem "d ${g.pinDir} 0700 root root -" cfg.systemd.tmpfiles.rules
        # An unconfirmed release is undone before the game starts at boot, and by a timer
        # that nothing but the command starts.
        && nixpkgs.lib.hasSuffix " boot" pb.serviceConfig.ExecStart && pb.serviceConfig.RemainAfterExit
        && builtins.elem "svc-game.service" pb.before && builtins.elem "svc-game-pin-boot.service" b.wants
        && nixpkgs.lib.hasSuffix " revert" pr.serviceConfig.ExecStart
        && pt.wantedBy == [ ] && pt.timerConfig.OnActiveSec == "900s" && g.confirmSeconds == 900
        && pb.onFailure == b.onFailure && pr.onFailure == b.onFailure
        && g.verifyStatusFailureThreshold == 3
        && v.environment.VERIFY_STATUS_FAILURE_THRESHOLD == toString g.verifyStatusFailureThreshold
        && v.serviceConfig.RuntimeDirectory == "svc-game-verify"
        && v.serviceConfig.RuntimeDirectoryMode == "0700"
        && v.serviceConfig.RuntimeDirectoryPreserve == "yes"
        && nixpkgs.lib.hasPrefix "/nix/store/" b.environment.TS
        && b.onFailure == [ "sancta-soul-mirror-alert@%N.service" ]
        && v.onFailure == b.onFailure
        && !(coupled b) && !(coupled v)
        && builtins.elem "timers.target" t.wantedBy
        && builtins.elem "d ${g.dir} 0700 root root -" cfg.systemd.tmpfiles.rules
        && !(nixpkgs.lib.hasInfix "serve reset" (builtins.readFile ../hosts/sancta-choir/svc-game.sh))
      then true
      else builtins.throw "FAIL: svc-game units not as reviewed";

    # The svc-game dir option accepts only one canonical level under /var/lib.
    sancta-choir-svc-game-dir-type =
      let
        t = self.nixosConfigurations.sancta-choir.options.sancta.svcGame.dir.type;
        bad = [ "/var/lib//x" "/var/lib/./x" "/var/lib/../x" "/var/lib/x/" "/var/lib/x/y" "/tmp/x" "var/lib/x" "/var/lib/X" "/var/lib/" ];
      in
      if t.check "/var/lib/svc-game" && !(builtins.any t.check bad)
      then true
      else builtins.throw "FAIL: svc-game dir type accepts a non-canonical path";

    rpi5-serve-alert-identity =
      let
        units = self.nixosConfigurations.rpi5-full.config.systemd.services;
        allowlist = units.rpi5-serve-allowlist;
        reset = allowlist.serviceConfig.ExecStartPost;
        inherit (nixpkgs.lib) hasInfix hasPrefix hasSuffix;
      in
      if allowlist.onFailure == [ "vigil-failed@rpi5-serve-allowlist.service" ]
        && units.vigil.onFailure == [ "vigil-failed.service" ]
        && hasSuffix "/bin/vigil failed %i" units."vigil-failed@".serviceConfig.ExecStart
        && hasSuffix "/bin/vigil failed" units.vigil-failed.serviceConfig.ExecStart
        && builtins.length reset == 1
        && hasPrefix "/nix/store/" (builtins.head reset)
        && hasSuffix "/bin/rpi5-serve-allowlist-post-start" (builtins.head reset)
        && hasInfix "/bin/setpriv --reuid vigil --regid vigil --clear-groups -- " allowlist.postStart
        && hasSuffix "/bin/rm -f /var/lib/vigil/nota-sent/rpi5-serve-allowlist\n" allowlist.postStart
      then true
      else builtins.throw "FAIL: rpi5 Serve allowlist must use a distinct alert identity from Vigil";

    rpi5-serve-and-kindle =
      let
        base = self.nixosConfigurations.rpi5-full;
        cfg = base.config;
        inherit (cfg.systemd) services sockets timers;
        tidy = services.rpi5-serve-tidy;
        allowlist = services.rpi5-serve-allowlist;
        kindleService = services.kindle-stub;
        kindle = kindleService.serviceConfig;
        listener = sockets.kindle-stub.socketConfig;
        restartTrigger = c: c.systemd.services.kindle-stub.unitConfig.X-Restart-Triggers;
        withListener = settings: (base.extendModules {
          modules = [{ customModules.kindleStub = settings; }];
        }).config;
        firewallRule = "-p tcp -s 192.168.30.0/24 -d 192.168.1.37 --dport 80 -j nixos-fw-accept";
        inherit (nixpkgs.lib) hasInfix hasSuffix;
      in
      if tidy.serviceConfig.Type == "oneshot" && tidy.serviceConfig.RemainAfterExit
        && builtins.elem "multi-user.target" tidy.wantedBy
        && builtins.elem "tailscaled.service" tidy.after
        && hasSuffix " tidy" tidy.serviceConfig.ExecStart
        && allowlist.serviceConfig.Type == "oneshot" && allowlist.wantedBy == [ ]
        && hasSuffix " allowlist" allowlist.serviceConfig.ExecStart
        && allowlist.environment.ALLOWED_PORTS == "[3001,5678,8123]"
        && allowlist.environment.ALLOWED_SERVICES == "[]"
        && builtins.elem "rpi5-serve-tidy.service" allowlist.after
        && builtins.elem "timers.target" timers.rpi5-serve-allowlist.wantedBy
        && timers.rpi5-serve-allowlist.timerConfig.OnUnitActiveSec == "15min"
        && kindle.DynamicUser && kindle.NoNewPrivileges && kindle.ProtectHome && kindle.PrivateTmp
        && kindle.ProtectSystem == "strict" && kindle.CapabilityBoundingSet == ""
        && !(kindle ? AmbientCapabilities)
        && kindle.Sockets == "kindle-stub.socket"
        && kindleService.notSocketActivated
        && kindleService.restartTriggers == [ cfg.systemd.units."kindle-stub.socket".unit ]
        && restartTrigger cfg != restartTrigger (withListener { bindAddress = nixpkgs.lib.mkForce "192.168.1.38"; })
        && restartTrigger cfg != restartTrigger (withListener { port = 8080; })
        && listener.ListenStream == "192.168.1.37:80"
        && listener.IPAddressAllow == [ "192.168.30.0/24" ] && listener.IPAddressDeny == "any"
        && kindle.IPAddressAllow == listener.IPAddressAllow && kindle.IPAddressDeny == listener.IPAddressDeny
        && hasInfix "iptables -I nixos-fw ${firewallRule}" cfg.networking.firewall.extraCommands
        && hasInfix "iptables -D nixos-fw ${firewallRule}" cfg.networking.firewall.extraStopCommands
      then true
      else builtins.throw "FAIL: rpi5 Serve cleanup, allowlist, or Kindle listener wiring";

    # The stage-4 dead-man is installed, its wrapper sets every tool as an
    # absolute store path, and the config never schedules it (no unit or timer
    # by name, and no service runs it); it is armed by hand as a transient timer.
    sancta-choir-ssh-revert-installed =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        pkg = nixpkgs.lib.findFirst (p: (p.name or "") == "choir-ssh-revert") null cfg.environment.systemPackages;
        names = builtins.attrNames cfg.systemd.services ++ builtins.attrNames cfg.systemd.timers;
        absolute = v: nixpkgs.lib.hasInfix "\nexport ${v}=/nix/store/" "\n${pkg.text}";
        runsIt = n:
          let s = cfg.systemd.services.${n}; in
          nixpkgs.lib.hasInfix "choir-ssh-revert" ((s.script or "") + toString (s.serviceConfig.ExecStart or ""));
      in
      if pkg != null
        && builtins.all absolute [ "TS" "SYSTEMCTL" "JQ" "LOGGER" "SLEEP" "TIMEOUT" ]
        && nixpkgs.lib.hasInfix "\nexport TRIES=10\n" pkg.text && nixpkgs.lib.hasInfix "\nexport TS_LIMIT=20\n" pkg.text
        && !(builtins.any (n: nixpkgs.lib.hasInfix "ssh-revert" n) names)
        && !(builtins.any runsIt (builtins.attrNames cfg.systemd.services))
      then true
      else builtins.throw "FAIL: choir-ssh-revert missing, a tool path not absolute, or scheduled by the config";

    sancta-choir-acked-inbox =
      let
        host = self.nixosConfigurations.sancta-choir;
        inherit (nixpkgs.lib) hasInfix hasPrefix hasSuffix;
        cfg = host.config;
        file = "ssh/authorized_keys.sancta-inbox-2222";
        key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM inbox-fixture";
        withKey = (host.extendModules {
          modules = [{ services.sancta-inbox.publicKey = nixpkgs.lib.mkForce key; }];
        }).config;
        # The module's own default is "no writer key": evaluate it with the host's key removed.
        noKey = (host.extendModules {
          modules = [{ services.sancta-inbox.publicKey = nixpkgs.lib.mkForce null; }];
        }).config;
        writer = withKey.users.users.sancta-inbox;
        line = withKey.environment.etc.${file}.text;
        command = withKey.services.sancta-inbox.writerCommand;
        extra = withKey.services.openssh.extraConfig;
        watcher = cfg.systemd.paths.sancta-inbox-mark;
        soul = "/var/lib/sancta/.claude";
        soulService = "sancta-soul-mount.service";
        inbox = "${soul}/index/inbox";
        mount = builtins.head (builtins.filter (m: m.where == "/run/sancta-inbox-writer") cfg.systemd.mounts);
        socket = cfg.systemd.sockets.sancta-inbox-status.socketConfig;
        hasNoStartDependencies = unit: builtins.all
          (dependency: !(builtins.hasAttr dependency unit.unitConfig))
          [ "Requires" "Wants" "BindsTo" "RequiresMountsFor" "WantsMountsFor" ];
        timersSkipUnmountedSoul = name:
          let
            service = cfg.systemd.services.${name};
            timer = cfg.systemd.timers.${name};
          in
          hasNoStartDependencies timer && hasNoStartDependencies service
          && builtins.elem "sancta-inbox-setup.service" service.after
          && (service.unitConfig.ConditionPathIsMountPoint or null) == soul
          && (service.unitConfig.ConditionPathExists or null) == inbox
          && !(service.unitConfig ? AssertPathIsMountPoint);
        checks = {
          noWriterKeyByDefault = host.options.services.sancta-inbox.publicKey.default == null
            && noKey.services.sancta-inbox.publicKey == null
            && !(builtins.hasAttr file noKey.environment.etc)
            && noKey.users.users.sancta-inbox.openssh.authorizedKeys.keys == [ ];
          hostWriterKeyIsTheMacKey = cfg.services.sancta-inbox.publicKey
            == "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIH36oXo/Bn12KP7vrQRvnoARzL10wRCy22peSwyg+10w sancta-inbox@mac";
          restricted = line == ''
            restrict,command="${command}",from="100.77.178.43,fd7a:115c:a1e0::a73a:b22b" ${key}
          '' && withKey.environment.etc.${file}.mode == "0444";
          noShell = writer.isSystemUser && writer.shell == command
            && hasPrefix "/nix/store/" command && hasSuffix "/bin/sancta-inbox-write" command
            && writer.extraGroups == [ ];
          onlyTailnetListener = hasInfix "Match User sancta-inbox LocalPort 2222\n  AuthorizedKeysFile /etc/${file}\n  AuthenticationMethods publickey\n  DisableForwarding yes\n  PermitTTY no\n  PermitUserRC no\n  SetEnv SANCTA_INBOX_OPENSSH=1" extra;
          pathMarker = watcher.pathConfig.PathChanged == inbox
            && cfg.systemd.services.sancta-inbox-mark.serviceConfig.User == "sancta"
            && hasSuffix "/bin/sancta-inbox-mark" cfg.systemd.services.sancta-inbox-mark.serviceConfig.ExecStart;
          periodicMarker = (cfg.systemd.timers.sancta-inbox-mark.timerConfig.OnCalendar or null) == "minutely"
            && builtins.elem "timers.target" cfg.systemd.timers.sancta-inbox-mark.wantedBy;
          periodicCleanup = (cfg.systemd.timers.sancta-inbox-cleanup.timerConfig.OnCalendar or null) == "daily"
            && cfg.systemd.timers.sancta-inbox-cleanup.timerConfig.Persistent
            && builtins.elem "timers.target" cfg.systemd.timers.sancta-inbox-cleanup.wantedBy
            && hasSuffix "/bin/sancta-inbox-cleanup" cfg.systemd.services.sancta-inbox-cleanup.serviceConfig.ExecStart;
          markerSkipsUnmountedSoul = timersSkipUnmountedSoul "sancta-inbox-mark";
          cleanupSkipsUnmountedSoul = timersSkipUnmountedSoul "sancta-inbox-cleanup";
          isolatedMount = mount.what == inbox
            && mount.options == "bind,nosuid,nodev,noexec"
            && mount.mountConfig.DirectoryMode == "0700"
            && mount.unitConfig.AssertPathIsMountPoint == soul;
          writerStopsBeforeSoulUnmount = builtins.all (builtins.elem soulService)
            [ mount.requires mount.after mount.bindsTo mount.partOf ]
          && builtins.elem "sancta-soul-open.service" cfg.systemd.services.sancta-soul-mount.after
          && builtins.elem "sancta-soul-open.service" cfg.systemd.services.sancta-soul-mount.requires;
          readOnlyStatus = socket.ListenStream == "/run/sancta-inbox-status.sock"
            && socket.SocketMode == "0660" && socket.SocketGroup == "sancta-inbox-status"
            && cfg.systemd.services."sancta-inbox-status@".serviceConfig.ProtectSystem == "strict";
          membraneSkipsHook = cfg.systemd.services.sancta-worker.environment.SANCTA_INBOX_SKIP_HOOK == "1";
          # The page reads one named conversation and never resumes or saves one.
          pageReadsNamedConversation =
            let
              worker = cfg.systemd.services.sancta-worker;
              args = builtins.fromJSON worker.environment.CLAUDE_ARGS_JSON;
              number = cfg.services.sancta-worker.session;
              after = flag: builtins.elemAt args (nixpkgs.lib.lists.findFirstIndex (a: a == flag) null args + 1);
            in
            worker.environment.SANCTA_CONVERSATION
            == "/var/lib/sancta/.claude/projects/-home-nixos/${number}.jsonl"
            && worker.unitConfig.ConditionPathExists == "/var/lib/sancta/session/${number}"
            && builtins.elem "--no-session-persistence" args
            && !(builtins.any (a: hasPrefix "--resume" a || hasPrefix "--continue" a || hasPrefix "-r" a || hasPrefix "-c" a) args)
            && after "--model" == "claude-opus-5-6"
            && after "--max-budget-usd" == "2.00"
            && after "--tools" == "Read,Grep,Glob"
            && after "--permission-mode" == "default"
            && builtins.elem "--safe-mode" args
            && !(builtins.elem "Read,Grep,Glob" (nixpkgs.lib.drop (nixpkgs.lib.lists.findFirstIndex (a: a == "--permission-mode") null args) args))
            && worker.environment.SANCTA_STATE == "/run/sancta-worker"
            # The host's hooks for Sancta's own session find no interpreter here.
            && !(builtins.any (name: nixpkgs.lib.hasInfix name worker.environment.PATH) [ "nodejs" "-bash" "python3" ])
            && worker.serviceConfig.RuntimeDirectory == "sancta-worker"
            && worker.serviceConfig.RuntimeDirectoryMode == "0700"
            && builtins.all
              (folder: !(builtins.tryEval (builtins.deepSeq
                (host.extendModules { modules = [{ services.sancta-worker.readableFolders = nixpkgs.lib.mkForce [ folder ]; }]; }).config.services.sancta-worker.readableFolders
                true)).success)
              [ "/var/lib/sancta/.claude/index/jurnal/../../projects" "/var/lib/sancta/./.claude" "/var/lib/sancta/.." "/run/agenix" ]
            && worker.serviceConfig.PrivateTmp
            && worker.serviceConfig.ReadWritePaths == [ "/var/lib/sancta/.claude/index" ];
        };
        failed = builtins.attrNames (nixpkgs.lib.filterAttrs (_: ok: !ok) checks);
      in
      if failed == [ ] then true
      else builtins.throw "FAIL: Sancta inbox wiring — ${builtins.toJSON failed}";

    sancta-choir-ssh-diag-account =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        u = cfg.users.users.diag;
        failed = nixpkgs.lib.filter (c: !c.ok) [
          { ok = u.isNormalUser; what = "diag is a normal user"; }
          { ok = nixpkgs.lib.sort builtins.lessThan u.extraGroups == [ "sancta-inbox-status" "systemd-journal" ]; what = "diag can read journals and query the inbox status socket"; }
          { ok = !(builtins.any (r: builtins.elem "diag" (r.users or [ ]) || builtins.elem "diag" (r.groups or [ ])) cfg.security.sudo.extraRules); what = "diag has no sudo rule"; }
          { ok = (u.linger or null) != true; what = "diag has no linger"; }
          { ok = u.password == null && u.hashedPassword == null && u.hashedPasswordFile == null && u.initialPassword == null && u.initialHashedPassword == null; what = "diag has no password"; }
          { ok = !(builtins.elem "diag" cfg.services.soc-vigil-alarms.namedAccounts); what = "diag is not a soc-audit named account"; }
        ];
      in
      if failed == [ ] then true
      else builtins.throw "FAIL: diag account — failed checks: ${builtins.toJSON (map (c: c.what) failed)}";

    sancta-choir-ssh-diag-keyfile =
      let
        key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIAGDIAGDIAGDIAGDIAGDIAGDIAGDIAGDIAGDIAG diag-test";
        cfg = (self.nixosConfigurations.sancta-choir.extendModules {
          modules = [{
            sancta-choir.adminKeys.diag = nixpkgs.lib.mkForce [ key ];
            sancta-choir.adminKeys.macAddresses = nixpkgs.lib.mkForce [ "100.64.0.9" "fd7a:115c:a1e0::9" ];
          }];
        }).config;
        e = cfg.environment.etc."ssh/authorized_keys.diag-2222";
        lines = nixpkgs.lib.splitString "\n" (nixpkgs.lib.removeSuffix "\n" e.text);
        line = builtins.head lines;
        prefix = "restrict,command=\"";
        suffix = "/bin/choir-diag\",from=\"100.64.0.9,fd7a:115c:a1e0::9\" ${key}";
        mid = nixpkgs.lib.removeSuffix suffix (nixpkgs.lib.removePrefix prefix line);
      in
      if builtins.length lines == 1
        && nixpkgs.lib.hasPrefix prefix line && nixpkgs.lib.hasSuffix suffix line
        && nixpkgs.lib.hasPrefix "/nix/store/" mid && nixpkgs.lib.hasSuffix "-choir-diag" mid
        && !(nixpkgs.lib.hasInfix "/" (nixpkgs.lib.removePrefix "/nix/store/" mid))
        && e.mode == "0444" && e.user == "root" && e.group == "root"
        # The key is not also in the global (port 22) key file.
        && cfg.users.users.diag.openssh.authorizedKeys.keys == [ ]
        && !(cfg.environment.etc ? "ssh/authorized_keys.d/diag" && nixpkgs.lib.hasInfix "diag-test" (cfg.environment.etc."ssh/authorized_keys.d/diag".text or ""))
      then true
      else builtins.throw "FAIL: diag key file: ${builtins.toJSON lines}";

    sancta-choir-ssh-diag-match-block =
      let
        extra = self.nixosConfigurations.sancta-choir.config.services.openssh.extraConfig;
        block = "Match User diag LocalPort 2222\n  AuthorizedKeysFile /etc/ssh/authorized_keys.diag-2222\n  AllowTcpForwarding no\n  AllowStreamLocalForwarding no\n  AllowAgentForwarding no\n  PermitTTY no\n  X11Forwarding no\n";
        before = builtins.head (nixpkgs.lib.splitString "Match User diag LocalPort 2222" extra);
        allow = builtins.filter (l: nixpkgs.lib.hasPrefix "  AllowUsers" l) (nixpkgs.lib.splitString "\n" extra);
        words = nixpkgs.lib.splitString " " (nixpkgs.lib.removePrefix "  AllowUsers " (builtins.head allow));
      in
      if nixpkgs.lib.hasInfix block extra
        && !(nixpkgs.lib.hasInfix "Match LocalPort 2222" before)
        && builtins.length (nixpkgs.lib.splitString "\nMatch LocalPort 2222\n" extra) == 2
        && builtins.length allow == 1 && builtins.elem "diag" words && !(builtins.elem "root" words)
        && nixpkgs.lib.hasInfix "Match LocalPort 22\n  DenyUsers alexandru agent diag sancta sancta-inbox\n" extra
        # diag is not named in the alexandru,agent block that reads authorized_keys.d.
        && nixpkgs.lib.hasInfix "Match User alexandru,agent\n  AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u\n" extra
      then true
      else builtins.throw "FAIL: diag Match block missing/misordered:\n${extra}";

    sancta-choir-errorflow-alert =
      let
        inherit (nixpkgs) lib;
        choir = self.nixosConfigurations.sancta-choir;
        base = choir.config;
        key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI${lib.concatStrings (lib.replicate 43 "A")} relay-test";
        addresses = [ "100.64.0.9" "fd7a:115c:a1e0::9" ];
        extend = enable: publicKey: macAddresses: extra: (choir.extendModules {
          modules = [
            {
              services.errorflow-alert.enable = lib.mkForce enable;
              services.errorflow-alert.publicKey = publicKey;
              services.errorflow-alert.tailscaleSshAclChecked = lib.mkDefault true;
              sancta-choir.adminKeys.macAddresses = lib.mkForce macAddresses;
            }
            extra
          ];
        }).config;
        cfg = extend true key addresses { };
        unprovisioned = extend true null addresses { };
        disabledWithKey = extend false key addresses { };
        # Choir's rendered extraConfig on origin/main at bbcf96a3c, with only the
        # SFTP server's package path normalized so OpenSSH upgrades can change it.
        # NixOS 26.11 (OpenSSH 10.6p2): the rendered config drops "Banner none"
        # (now the default). Host keys stay pinned to rsa and ed25519
        # (networking.nix), so no new HostKey line. No other line changed
        # against 25.11 (hash d1868f36...).
        inactiveSshHash = "ba927647c56f3bd71a67c10b855c8926ce8aba081d526e9610a15071665fe5f1";
        sameInactiveSsh = c:
          let
            ssh = c.services.openssh;
            text = lib.replaceStrings
              [ "${ssh.package}/libexec/sftp-server" ]
              [ "/libexec/sftp-server" ]
              ssh.extraConfig;
          in
          builtins.hashString "sha256" text == inactiveSshHash;
        keyFile = "ssh/authorized_keys.errorflow-alert-2223";
        sshdConfigFile = "ssh/errorflow-alert-sshd_config";
        absent = c:
          !(c.users.users ? errorflow-alert || c.users.users ? errorflow-send
            || c.users.groups ? errorflow-alert || c.users.groups ? errorflow-send
            || c.environment.etc ? ${keyFile} || c.environment.etc ? ${sshdConfigFile}
            || c.systemd.sockets ? errorflow-alert || c.systemd.services ? errorflow-alert-sshd
            || c.environment.etc ? "pam.d/errorflow-alert-sshd" || c.systemd.services ? errorflow-alert-ledger
            || c.systemd.services ? errorflow-alert-send || c.systemd.services ? errorflow-alert-overflow
            || c.systemd.timers ? errorflow-alert-overflow
            || lib.any (lib.hasInfix "errorflow-alert") c.systemd.tmpfiles.rules
            || lib.hasInfix "errorflow-alert" c.services.openssh.extraConfig);
        rejects = c: lib.any
          (a: !a.assertion && lib.hasPrefix "errorflow-alert requires" a.message)
          c.assertions;
        keyEntry = cfg.environment.etc.${keyFile};
        account = cfg.users.users.errorflow-alert;
        sendUser = cfg.users.users.errorflow-send;
        privateAccount = user: group:
          user.isSystemUser && user.group == group && user.extraGroups == [ ]
          && !user.createHome && user.home == "/var/empty" && user.linger != true
          && user.password == null && user.hashedPassword == null && user.hashedPasswordFile == null
          && user.initialPassword == null && user.initialHashedPassword == null
          && user.openssh.authorizedKeys.keys == [ ] && user.openssh.authorizedKeys.keyFiles == [ ];
        package = lib.removeSuffix "/bin/errorflow-alert-gate" account.shell;
        ssh = cfg.services.openssh.extraConfig;
        genericMatch = "Match LocalPort 2222";
        sshdUnit = cfg.systemd.services.errorflow-alert-sshd;
        sshdText = cfg.systemd.units."errorflow-alert-sshd.service".text;
        sshdPreStart = sshdUnit.serviceConfig.ExecStartPre or "";
        rejectsRenderedUnit = text:
          let
            overridden = extend true key addresses {
              systemd.units."errorflow-alert-sshd.service".text = lib.mkForce text;
            };
          in
          lib.any (a: !a.assertion && lib.hasPrefix "errorflow-alert requires the dedicated sshd" a.message)
            overridden.assertions
          && !(builtins.tryEval (forceEval overridden)).success;
        relaySsh = cfg.environment.etc.${sshdConfigFile}.text;
        socketUnit = cfg.systemd.sockets.errorflow-alert;
        sendUnit = cfg.systemd.services.errorflow-alert-send;
        overflowUnit = cfg.systemd.services.errorflow-alert-overflow;
        socket = socketUnit.socketConfig;
        send = sendUnit.serviceConfig;
        overflow = overflowUnit.serviceConfig;
        ledgerUnitName = "errorflow-alert-ledger.service";
        requiresLedger = unit: lib.elem ledgerUnitName unit.requires && lib.elem ledgerUnitName unit.after;
        timer = cfg.systemd.timers.errorflow-alert-overflow;
        credentialPath = cfg.age.secrets.backup-telegram-env.path;
        dedicated = extend true key addresses {
          services.errorflow-alert.telegramSecret = "relay-test";
          age.secrets.relay-test = {
            # Eval-only metadata. There is no secret material in this fixture.
            file = base.age.secrets.backup-telegram-env.file;
            path = "/run/agenix/relay-test";
          };
        };
        sandbox = service:
          service.User == "errorflow-send" && service.Group == "errorflow-send"
          && service.NoNewPrivileges && service.ProtectSystem == "strict" && service.ProtectHome
          && service.PrivateTmp && service.PrivateDevices && service.UMask == "0077"
          && service.CapabilityBoundingSet == "" && service.AmbientCapabilities == ""
          && service.RestrictAddressFamilies == [ "AF_UNIX" "AF_INET" "AF_INET6" ]
          && service.StateDirectory == "errorflow-alert" && service.StateDirectoryMode == "0700";
        cleanUnit = name:
          let unit = cfg.systemd.units."${name}.service".text;
          in lib.hasInfix "LoadCredential=telegram-env:${credentialPath}\n" unit
            && lib.hasInfix "SetCredential=telegram-env:unavailable\n" unit
            && lib.all (value: !(lib.hasInfix value unit))
            [ "EnvironmentFile=" "TELEGRAM_BOT_TOKEN" "TELEGRAM_CHAT_ID" "backup-telegram-env.age" ];
        checks = {
          disabled = !base.services.errorflow-alert.enable && base.services.errorflow-alert.publicKey == null
            && !base.services.errorflow-alert.tailscaleSshAclChecked
            && absent base && absent unprovisioned && absent disabledWithKey;
          inactiveSsh = lib.all sameInactiveSsh [ base unprovisioned disabledWithKey ];
          enabled = !rejects cfg;
          activationGates = lib.all (override: rejects (extend true key addresses override)) [
            { services.errorflow-alert.tailscaleSshAclChecked = false; }
            { systemd.services.errorflow-alert-sshd.enable = false; }
            { systemd.services.errorflow-alert-sshd.serviceConfig.TasksMax = lib.mkForce "infinity"; }
            { systemd.services.errorflow-alert-sshd.serviceConfig.MemoryMax = lib.mkForce "infinity"; }
            { environment.etc.${sshdConfigFile}.text = lib.mkForce "Port 2223\n"; }
            { security.pam.services.errorflow-alert-sshd.startSession = lib.mkForce true; }
            { networking.firewall.allowedTCPPorts = [ 2223 ]; }
            { networking.firewall.interfaces.eth0.allowedTCPPortRanges = [{ from = 2200; to = 2300; }]; }
          ];
          renderedLimits = lib.all rejectsRenderedUnit [
            (lib.replaceStrings [ "TasksMax=32\n" ] [ "" ] sshdText)
            (lib.replaceStrings [ "MemoryMax=128M\n" ] [ "" ] sshdText)
            (lib.replaceStrings [ "TasksMax=32\n" ] [ "TasksMax=32\nTasksMax = infinity\n" ] sshdText)
          ];
          runtimeLimits = lib.hasSuffix "-errorflow-alert-listen-addresses" sshdPreStart
            && lib.all (line: lib.elem line (lib.splitString "\n" sshdText)) [
            "ExecStartPre=${sshdPreStart}"
            "MemorySwapMax=0"
          ];
          invalidKeys = lib.all (bad: rejects (extend true bad addresses { })) [
            "restrict ${key}"
            "${key}\n${key}"
            "${key}\r"
            "${key} extra"
            "${key}\textra"
            (lib.replaceStrings [ "ssh-ed25519" ] [ "ssh-rsa" ] key)
            "ssh-ed25519 AAAA"
          ];
          invalidAddresses = lib.all (bad: rejects (extend true key bad { })) [
            [ ]
            [ "100.64.0.9" ]
            [ "100.64.0.9" "fd7a:115c:a1e0::9" "::1" ]
            [ "100.64.0.9/32" "fd7a:115c:a1e0::9" ]
            [ "100.64.0.256" "fd7a:115c:a1e0::9" ]
            [ "100.63.0.9" "fd7a:115c:a1e0::9" ]
            [ "100.64.0.9" "fd7a:115c:a1e0::9/128" ]
            [ "100.64.0.9" "fd7a:115c:a1e0:::9" ]
            [ "100.64.0.9" "fd7a:115c:a1e0:1:2:3:4:5:6" ]
            [ "100.64.0.9" "fd7a:115c:a1e1::9" ]
            [ "100.64.0.9,127.0.0.1" "fd7a:115c:a1e0::9" ]
          ];
          accounts = privateAccount account "errorflow-alert" && privateAccount sendUser "errorflow-send"
            && cfg.users.groups ? errorflow-alert && cfg.users.groups ? errorflow-send
            && lib.hasPrefix "/nix/store/" package && lib.hasSuffix "-errorflow-alert" package
            && lib.all
            (rule: lib.intersectLists [ "errorflow-alert" "errorflow-send" ]
              ((rule.users or [ ]) ++ (rule.groups or [ ])) == [ ])
            cfg.security.sudo.extraRules;
          key = keyEntry.text == ''restrict,from="100.64.0.9,fd7a:115c:a1e0::9",command="${package}/bin/errorflow-alert-submit" ${key}'' + "\n"
            && keyEntry.mode == "0444" && keyEntry.user == "root" && keyEntry.group == "root";
          ssh = lib.hasInfix "Match LocalPort 22\n  DenyUsers alexandru agent diag sancta sancta-inbox errorflow-alert\n" ssh
            && lib.hasInfix "${genericMatch}\n  AllowUsers alexandru agent sancta diag sancta-inbox\n" ssh
            && !(lib.hasInfix keyFile ssh)
            && lib.all (line: lib.elem line (lib.splitString "\n" relaySsh)) [
            "Port 2223"
            "ListenAddress 127.0.0.1"
            "ListenAddress ::1"
            "Include /run/errorflow-alert-sshd/tailnet.conf"
            "AllowUsers errorflow-alert"
            "AuthorizedKeysFile /etc/${keyFile}"
            "AuthorizedKeysCommand none"
            "TrustedUserCAKeys none"
            "AuthenticationMethods publickey"
            "DisableForwarding yes"
            "PermitTTY no"
            "PermitUserRC no"
            "PAMServiceName errorflow-alert-sshd"
            "MaxSessions 1"
            "PerSourcePenalties crash:30s max:30s"
            "UnusedConnectionTimeout 15s"
            "ChannelTimeout session:*=20s"
            "ClientAliveInterval 5s"
            "ClientAliveCountMax 2"
          ]
            && sshdUnit.serviceConfig.TasksMax == 32 && sshdUnit.serviceConfig.MemoryMax == "128M"
            && lib.elem "firewall.service" sshdUnit.bindsTo && lib.elem "firewall.service" sshdUnit.after
            && !cfg.security.pam.services.errorflow-alert-sshd.startSession;
          transport = !cfg.services.openssh.openFirewall && cfg.networking.firewall.enable
            && builtins.elem "tailscale0" cfg.networking.firewall.trustedInterfaces
            && builtins.elem "--ssh" cfg.services.tailscale.extraUpFlags
            && cfg.networking.firewall.allowedTCPPorts == base.networking.firewall.allowedTCPPorts
            && cfg.networking.firewall.allowedTCPPortRanges == base.networking.firewall.allowedTCPPortRanges
            && cfg.networking.firewall.trustedInterfaces == base.networking.firewall.trustedInterfaces
            && cfg.networking.firewall.interfaces == base.networking.firewall.interfaces;
          socket = socket.ListenStream == "/run/errorflow-alert.sock" && socket.SocketMode == "0600"
            && socket.SocketUser == "errorflow-alert" && socket.SocketGroup == "errorflow-alert"
            && socket.Service == "errorflow-alert-send.service" && !socket.Accept && socket.Backlog == 8
            && socketUnit.wantedBy == [ "multi-user.target" ] && !socketUnit.unitConfig.DefaultDependencies;
          ledgerDependencies = lib.all requiresLedger [ socketUnit sendUnit overflowUnit ]
            && lib.elem "errorflow-alert.socket" cfg.systemd.services.errorflow-alert-ledger.wants;
          services = sandbox send && sandbox overflow && timer.timerConfig.OnCalendar == "minutely"
            && timer.wantedBy == [ "timers.target" ] && overflow.Type == "oneshot"
            && send.ExecStart == "${package}/bin/errorflow-alert-send"
            && overflow.ExecStart == send.ExecStart + " --overflow";
          credential = send.LoadCredential == [ "telegram-env:${credentialPath}" ]
            && overflow.LoadCredential == send.LoadCredential
            && !rejects dedicated
            && dedicated.systemd.services.errorflow-alert-send.serviceConfig.LoadCredential == [ "telegram-env:/run/agenix/relay-test" ]
            && rejects (extend true key addresses { services.errorflow-alert.telegramSecret = "absent"; })
            && lib.all
            (path: rejects (extend true key addresses {
              age.secrets.backup-telegram-env.path = lib.mkForce path;
            }))
            [ "/nix/store/relay-test" "/run/../nix/store/relay-test" ]
            && cleanUnit "errorflow-alert-send" && cleanUnit "errorflow-alert-overflow";
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
      in
      if failed == [ ] then forceEval cfg
      else builtins.throw "FAIL: choir urgent alert relay — ${builtins.toJSON failed}";

    # The Sancta agent commits under a declared noreply identity.
    sancta-choir-git-identity =
      let
        hm = self.nixosConfigurations.sancta-choir.config.home-manager.users.sancta;
        git = hm.programs.git;
        text = hm.xdg.configFile."git/config".text;
      in
      if git.enable
        && !(nixpkgs.lib.hasInfix "[gpg" text)
        && git.settings.user.name == "Sancta"
        && git.settings.user.email == "249759755+sanioc-code@users.noreply.github.com"
      then true
      else builtins.throw "FAIL: Sancta's git identity: ${builtins.toJSON git.settings.user}";

    # As shipped: exactly the owner's Mac diag key, rendered only into the
    # 2222-only key file with the forced dispatcher and the Mac's tailnet
    # addresses; nothing for diag in the global (port 22) key files.
    sancta-choir-ssh-diag-shipped =
      let
        cfg = self.nixosConfigurations.sancta-choir.config;
        key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG8d4J9izfwux3wlYMohSatSbH+jEuOSa3EJhpS44LWz choir-diag@mac";
        e = cfg.environment.etc."ssh/authorized_keys.diag-2222";
        lines = nixpkgs.lib.splitString "\n" (nixpkgs.lib.removeSuffix "\n" e.text);
        line = builtins.head lines;
      in
      if cfg.sancta-choir.adminKeys.diag == [ key ]
        && builtins.length lines == 1
        && nixpkgs.lib.hasPrefix "restrict,command=\"/nix/store/" line
        && nixpkgs.lib.hasSuffix "-choir-diag/bin/choir-diag\",from=\"100.77.178.43,fd7a:115c:a1e0::a73a:b22b\" ${key}" line
        && cfg.users.users.diag.openssh.authorizedKeys.keys == [ ]
        && cfg.users.users.diag.openssh.authorizedKeys.keyFiles == [ ]
        && !(cfg.environment.etc ? "ssh/authorized_keys.d/diag")
      then true
      else builtins.throw "FAIL: shipped diag key file: ${builtins.toJSON (e.text or null)}";

    sancta-choir-ssh-diag-nonplain-key-rejected = shouldFail "sancta-choir: option-bearing diag key rejected" {
      modules = [
        ../hosts/sancta-choir/ssh-admin.nix
        {
          sancta-choir.adminKeys.diag = [ "command=\"/bin/sh\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM evil" ];
          sancta-choir.adminKeys.macAddresses = [ "100.64.0.9" ];
        }
      ];
    };

    sancta-choir-ssh-diag-no-addresses-rejected = shouldFail "sancta-choir: diag keys without macAddresses rejected" {
      modules = [
        ../hosts/sancta-choir/ssh-admin.nix
        {
          sancta-choir.adminKeys.diag = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMMYDUMM a" ];
        }
      ];
    };

  };

  # ── Build the check derivation ──────────────────────────────────
  # Each test returns `true` on success or calls `builtins.throw` on
  # failure. Sequencing `builtins.deepSeq allResults` forces every test
  # to evaluate; a throw aborts immediately and `nix flake check` reports it.
  testNames = builtins.attrNames tests;
  testCount = builtins.length testNames;
  allResults = builtins.attrValues tests;
  # Inspect the generated symlink tree in the build phase. Reading it during
  # pure evaluation loses access to the linked package output's context.
  sanctaPolicy = "${self.nixosConfigurations.sancta-choir.config.environment.etc."systemd/user".source}/agt-mvp-sancta-.scope.d/50-resource-policy.conf";
  sanctaPolicyLines = [
    "[Scope]"
    "MemoryHigh=4G"
    "MemoryMax=5G"
    "MemorySwapMax=2G"
    "OOMPolicy=continue"
    "TimeoutStopSec=45"
  ];

in
pkgs.runCommand "module-eval-tests"
{
  nativeBuildInputs = [ pkgs.git pkgs.gnugrep ];
  passthru = { inherit tests; };
}
  # deepSeq ensures all test thunks are forced before the builder runs.
  (
    builtins.deepSeq allResults ''
      ${nixpkgs.lib.concatMapStringsSep "\n" (line: "grep -Fx -- ${nixpkgs.lib.escapeShellArg line} ${nixpkgs.lib.escapeShellArg sanctaPolicy} >/dev/null") sanctaPolicyLines}
      echo "Sancta generated backend resource policy passed"
      echo "All ${toString testCount} module evaluation tests passed:"
      ${builtins.concatStringsSep "\n" (map (name: "echo '  ✓ ${name}'") testNames)}
      echo "${toString testNames}" > $out
    ''
  )
