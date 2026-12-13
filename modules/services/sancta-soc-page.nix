# sancta-soc-page — rebuild the private SOC page once a day.
#
# THE DEFECT
# ----------
# gallery/soc.html (the one-pane SOC view: choir host layer read live, open
# code-scanning alerts, the plan) was only ever rebuilt when a live session
# happened to run `node gallery/soc.mjs` and then `node gallery/publish.mjs`.
# Between those runs the page kept showing its last reading with nothing on it
# saying how old that reading was. A security page that silently stops being
# current reads exactly like a calm one.
#
# THIS MODULE IS THE CLOCK, NOT THE BRAIN — same split as sancta-wq-tick and
# sancta-absent-guard. What the page reads and how it renders live in the INDEX
# repo (gallery/soc.mjs); what may be served lives in the INDEX repo's PII gate
# (gallery/publish.mjs). This module supplies the cadence, the environment, the
# sandbox, and one store-backed wrapper (sancta-soc-page.sh) whose only job is
# the promotion rule: a page and its .passed token arrive together or not at
# all, and a refused page never replaces a served one. The wrapper's header
# carries the full argument; tests/sancta-soc-page.nix drives it in both
# directions.
#
# THE ALARM IS THE FAILING UNIT. Generator failure (soc.mjs fails closed on a
# broken repo read), gate FAIL (1) and gate CLOSED (2) all exit non-zero: red in
# `systemctl --failed`, the gate's report in the journal, one line on the status
# bar (the unit is in services.sancta-statusline-refresh.units on choir), and a
# feed alert through the soul mirror's alert template — the same onFailure path
# sancta-doctrine-guard uses.
#
# WHAT IT DOES NOT PROVE: that the page is RIGHT. It proves it was rebuilt from
# live reads and passed the gate. A reader soc.mjs cannot reach is rendered as
# "unread" by soc.mjs itself, never guessed — that honesty lives there.

{ config, lib, options, pkgs, self, ... }:

let
  inherit (lib) mkIf mkOption mkEnableOption optional optionalAttrs types;
  inherit (import ../../lib/secrets.nix { inherit self; }) secret;
  cfg = config.services.sancta-soc-page;
  soulRoot = toString config.services.sancta-soul-volume.mountPoint;
  defaultHome = builtins.dirOf soulRoot;
  indexRoot = "${soulRoot}/index";
  galleryDir = "${indexRoot}/gallery";
  wrapper = ./sancta-soc-page.sh;
  stampScript = ./sancta-soc-page-stamp.sh;
  stateDir = "sancta-soc-page";
  tokenEnabled = cfg.githubTokenSecret != null;
  hasAgenix = options ? age.secrets;
  runtimeDir = "sancta-soc-page";
  credentialFile = "/run/credentials/sancta-soc-page.service/github-token";
  # The config version prevents gh from trying to migrate the supplied token.
  credentialGhConfig = pkgs.runCommand "sancta-soc-page-gh-config" { } ''
    mkdir -p "$out"
    printf '%s\n' 'version: 1' > "$out/config.yml"
    ln -s /dev/fd/3 "$out/hosts.yml"
  '';
  # Privileged mode makes Bash ignore environment-driven startup settings.
  # Keep the host's configured CA bundle and a PATH for gh's cat pager.
  credentialGh = pkgs.writeScriptBin "gh" ''
    #!${pkgs.bash}/bin/bash -p
    exec ${pkgs.coreutils}/bin/env -i \
      PATH=${pkgs.coreutils}/bin HOME=/run/${runtimeDir} LC_ALL=C \
      SSL_CERT_FILE=${config.security.pki.caBundle} \
      ${pkgs.bash}/bin/bash --noprofile --norc -p \
      ${./sancta-soc-page-gh.sh} ${pkgs.gh}/bin/gh ${credentialFile} ${credentialGhConfig} "$@"
  '';
  # Preserve the generator's installed-tools probe without exposing the system
  # profile's gh. A symlink to an uninstalled tool remains dangling.
  profileProbes = pkgs.runCommand "sancta-soc-page-probes" { } ''
    mkdir -p "$out/bin"
    for tool in lynis aide nmap; do
      ln -s "/run/current-system/sw/bin/$tool" "$out/bin/$tool"
    done
  '';
  servicePath = optional tokenEnabled credentialGh ++ [ pkgs.nodejs ]
    ++ optional (!tokenEnabled) pkgs.gh ++ [
    config.systemd.package
    pkgs.iproute2
    config.services.tailscale.package
    pkgs.util-linux
    pkgs.jq
    pkgs.coreutils
  ] ++ (if tokenEnabled then [
    pkgs.git
    pkgs.findutils
    pkgs.gnugrep
    pkgs.gnused
    profileProbes
  ] else [ "/run/current-system/sw" ]);
in
{
  options.services.sancta-soc-page = {
    enable = mkEnableOption "daily rebuild + gate of the private SOC gallery page";

    user = mkOption {
      type = types.str;
      default = "sancta";
      description = "Account that owns the INDEX repo and provides the default GitHub CLI login.";
    };

    githubTokenSecret = mkOption {
      type = types.nullOr (types.strMatching "[A-Za-z0-9_][A-Za-z0-9_.-]*");
      default = null;
      example = "sancta-soc-page-gh-token";
      description = ''
        Agenix secret name for the generator's read-only GitHub token. When
        set, the module loads secrets/<name>.age through a systemd credential.
        The default uses the service user's GitHub CLI login.
      '';
    };

    onCalendar = mkOption {
      type = types.str;
      default = "*-*-* 06:30:00";
      description = ''
        systemd OnCalendar. Daily: the code-scanning layer moves on the scale of
        days, and a page rebuilt every morning is never more than ~24h behind.
      '';
    };

    randomizedDelaySec = mkOption {
      type = types.str;
      default = "15m";
      description = "systemd RandomizedDelaySec, so the rebuild never lands on another unit's minute.";
    };

    timeoutStartSec = mkOption {
      type = types.str;
      default = "10m";
      description = ''
        One run is a handful of `gh api` calls (each with its own 20s timeout in
        soc.mjs, plus an un-timed paginated alerts read), `systemd-analyze
        security` (30s cap) and two gate passes. One hand run on choir with
        this unit's PATH and Environment took 7s (2026-11-10); ten leaves room for a slow GitHub without letting a
        hung read hold the lock forever.
      '';
    };

    stampPath = mkOption {
      type = types.str;
      readOnly = true;
      default = "/var/lib/${stateDir}/last-success";
      description = ''
        The rebuild's outcome, carried in one file's mtime (see
        sancta-soc-page-stamp.sh): now after a clean run, epoch + 1s after any
        other outcome. vigil reads it with its file `age` check, so watching
        this unit grants vigil no command execution. Read-only so the host's
        vigil contract and this module cannot drift apart unnoticed;
        tests/module-eval.nix asserts the two are equal on sancta-choir.
      '';
    };
  };

  config = mkIf cfg.enable ({
    assertions = optional tokenEnabled
      {
        assertion = hasAgenix;
        message = "services.sancta-soc-page.githubTokenSecret requires the agenix module.";
      } ++ [
      {
        assertion = config.services.sancta-soul-volume.enable or false;
        message = "services.sancta-soc-page requires services.sancta-soul-volume — the generator, the gate and the page all live on that mount.";
      }
      {
        # onFailure targets sancta-soul-mirror-alert@, declared only when the
        # mirror is enabled. Without it OnFailure= resolves to nothing and a red
        # run never reaches the feed (sancta-doctrine-guard carries the long form
        # of this argument).
        assertion = config.services.sancta-soul-mirror.enable or false;
        message = "services.sancta-soc-page requires services.sancta-soul-mirror — it raises alerts through that module's sancta-soul-mirror-alert@ template.";
      }
      {
        assertion = cfg.user == (config.services.sancta-soul-mirror.user or cfg.user);
        message = "services.sancta-soc-page.user must equal services.sancta-soul-mirror.user — the shared alert template runs as the mirror's user.";
      }
      {
        # The page is promoted into the directory the gallery SERVES. If the two
        # ever pointed at different trees, this unit would go green every day
        # while the gallery kept serving a page nobody rebuilds.
        assertion =
          !(config.services.sancta-gallery.enable or false)
            || toString config.services.sancta-gallery.galleryDir == galleryDir;
        message = "services.sancta-soc-page promotes into ${galleryDir}, but services.sancta-gallery.galleryDir is ${toString (config.services.sancta-gallery.galleryDir or "")} — the rebuilt page would never be served.";
      }
    ];

    systemd.services.sancta-soc-page = {
      description = "Rebuild and gate the private SOC gallery page";
      onFailure = [ "sancta-soul-mirror-alert@%N.service" ];
      after = [
        "sancta-soul-mount.service"
        "network-online.target"
      ];
      requires = [ "sancta-soul-mount.service" ];
      wants = [ "network-online.target" ];
      unitConfig.ConditionPathIsMountPoint = soulRoot;

      # THE PATH CONTRACT, read off gallery/soc.mjs and the wrapper (2026-11-10):
      #   nodejs     — soc.mjs, publish.mjs, negru/poarta.mjs (child of soc.mjs)
      #   gh         — code-scanning alerts, repo settings, runs, PR states
      #   systemd    — `systemctl is-active`, `systemd-analyze security`
      #   iproute2   — `ss -ltnH` (listening-socket scopes)
      #   tailscale  — `tailscale status --json` (estate)
      #   util-linux — `last` (logins), `flock` (wrapper)
      #   jq, coreutils — the wrapper's post-promotion hash check, mktemp/mv
      # The legacy PATH ends with the system profile for installed-tools
      # probes. Token mode lists its tools explicitly, including probe links.
      path = servicePath;
      # NixOS appends systemd's defaults to `path`, including the system profile.
      environment.PATH = mkIf tokenEnabled (lib.mkForce (lib.makeBinPath servicePath));

      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        # Store-backed wrapper: tests/unit-script-refs.nix can see it, and
        # tests/sancta-soc-page.nix drives this exact ExecStart.
        ExecStart = "${pkgs.bash}/bin/bash ${wrapper}";
        # Runs after every run, clean or not, with SERVICE_RESULT/EXIT_CODE/
        # EXIT_STATUS from systemd. Writes only inside StateDirectory below.
        ExecStopPost = "${pkgs.bash}/bin/bash ${stampScript}";
        # 0755 so the unprivileged vigil user can stat the stamp. The file is
        # empty: its mtime is the whole message, and it names nothing private.
        StateDirectory = stateDir;
        StateDirectoryMode = "0755";
        Environment = [
          "SANCTA_SOC_STAMP=${cfg.stampPath}"
          "SANCTA_SOC_INDEX=${indexRoot}"
          "SANCTA_SOC_OUT_DIR=${galleryDir}"
        ] ++ (if tokenEnabled then [
          "HOME=/run/${runtimeDir}"
          "GH_CONFIG_DIR=/run/${runtimeDir}"
        ] else [
          # The default gh login lives in $HOME/.config/gh.
          "HOME=${defaultHome}"
        ]);
        TimeoutStartSec = cfg.timeoutStartSec;
        Nice = 15;
        IOSchedulingClass = "idle";

        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = false;
        # THE WRITABLE SET, read off soc.mjs + the wrapper:
        #   gallery/ — the gate-passed stage dir, the two pages, their .passed
        #     tokens (generation and gating happen in the private /tmp). A
        #     DIRECTORY grant because promotion is rename(2) into it. This is
        #     the gallery's whole served tree; the wrapper writes only the four
        #     names it promotes plus its own .soc-stage.* directory.
        #   soc-history.jsonl — soc.mjs's history(): writeFileSync in place
        #     (O_TRUNC on the bound inode, no tmp + rename), so a FILE grant
        #     holds. If soc.mjs ever moves to tmp + rename this grant stops
        #     working and must be re-argued as a directory. `-` so a missing
        #     file skips the bind instead of failing the start; soc.mjs then
        #     swallows the EROFS and the page still renders (sparklines stop).
        ReadWritePaths = [
          galleryDir
          "-${indexRoot}/soc-history.jsonl"
        ];
        PrivateTmp = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        RestrictSUIDSGID = true;
        RestrictRealtime = true;
        LockPersonality = true;
        # AF_INET/6: gh to GitHub (un-narrowed, for the reason sancta-wq-tick
        # gives — a GitHub IP list goes stale and fails runs at 6am).
        # AF_UNIX: systemd D-Bus, tailscaled's socket. AF_NETLINK: `ss`. Drop
        # NETLINK and `ss` fails, soc.mjs renders the listener panel "unread",
        # and the unit stays green — so it is pinned in tests/module-eval.nix.
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
          "AF_NETLINK"
        ];
        SystemCallFilter = [ "@system-service" ];
      } // optionalAttrs tokenEnabled {
        LimitCORE = 0;
        MemorySwapMax = 0;
        RuntimeDirectory = "${runtimeDir}::ro";
        RuntimeDirectoryMode = "0700";
        InaccessiblePaths = map (home: "-${home}/.config/gh")
          (lib.unique [ defaultHome (config.users.users.${cfg.user}.home or defaultHome) ]);
        UnsetEnvironment = [
          "CREDENTIALS_DIRECTORY"
          "GH_TOKEN"
          "GITHUB_TOKEN"
          "GH_ENTERPRISE_TOKEN"
          "GITHUB_ENTERPRISE_TOKEN"
          "XDG_CONFIG_HOME"
          "DBUS_SESSION_BUS_ADDRESS"
        ];
        # No ProtectProc/ProcSubset here: the page reads live host state (ss, systemctl,
        # /proc/net, meminfo), and ProtectProc only limits what THIS unit sees; it does
        # not hide the unit from other sancta processes. The token travels by pipe.
      } // optionalAttrs (tokenEnabled && hasAgenix) {
        # systemd grants the service UID access to this file. The generator,
        # gate and other processes sharing that UID can still read it during
        # the run (documented residual).
        LoadCredential = "github-token:${config.age.secrets.${cfg.githubTokenSecret}.path}";
      };
    };

    # First deploy: vigil's soc-page contract stats stampPath, which only the
    # page's own ExecStopPost writes, and the timer's first OnCalendar can be a
    # day away (Persistent= catches up only after a recorded run). Until then
    # the contract reads NECITIT. This starts one real run while the stamp is
    # absent; its ExecStopPost writes the true outcome (now, or epoch + 1s on
    # failure). Never a seeded stamp. --no-block: the run neither holds up
    # the switch nor counts against it. Once the stamp exists this is skipped.
    systemd.services.sancta-soc-page-first-run = {
      description = "Start the first SOC page rebuild while its stamp is absent";
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "!${cfg.stampPath}";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${config.systemd.package}/bin/systemctl start --no-block sancta-soc-page.service";
      };
    };

    systemd.timers.sancta-soc-page = {
      description = "Daily rebuild of the private SOC gallery page";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
        RandomizedDelaySec = cfg.randomizedDelaySec;
      };
    };
  } // optionalAttrs hasAgenix {
    age.secrets = mkIf tokenEnabled {
      ${cfg.githubTokenSecret} = secret cfg.githubTokenSecret // {
        owner = "root";
        mode = "0400";
      };
    };
  });
}
