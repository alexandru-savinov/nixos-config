# sancta-choir — tailnet membrane gateway + Claude worker.
#
# Adapted (do NOT re-derive) from stage/sancta-hetzner-host's
# hosts/sancta-core/membrane-worker.nix, which itself slimmed the SANCTA
# WORKER pattern from modules/services/openclaw.nix + sancta-claw's
# openclaw-service.nix. The long-running relay consumes only membrane-approved
# inbox records, invokes one turn at a time, and writes successful responses to
# comm-replies.jsonl for /sim.
#
# A turn does NOT resume a session. Resuming reads the whole conversation again
# with every message, and a session that runs elsewhere at the same time refuses
# it or is split by it. The relay instead reads the plain texts of the one
# conversation named by `session` (membrane/conversation.mjs, read-only, bounded
# in size) and hands them to a new, unsaved conversation as data, together with
# the last exchanges of the page. If that conversation is missing or looks
# unexpected, the page says so and nothing is sent; there is no other source.
#
#   claude -p \
#     --input-format  stream-json \
#     --output-format stream-json \
#     --no-session-persistence \
#     --model <model> \
#     --strict-mcp-config \
#     --tools <READ-ONLY set> \
#     --allowedTools <reading in the named folders> \
#     --disallowedTools <places that are never read> \
#     --max-budget-usd <cap>
#
# CLI CONTRACT VERIFIED 2026-07-20 against the installed, flake-pinned Claude
# Code 2.1.215: --strict-mcp-config, --tools, --allowedTools, and
# --max-budget-usd are all present in `claude --help`. The --safe-mode path was
# exercised by a successful isolated headless invocation. The --tools
# availability boundary plus --allowedTools headless auto-approval matches the
# deployed sancta-heartbeat-tick pattern in
# modules/services/sancta-heartbeat-tick.nix.
# The inline `--mcp-config '{"mcpServers":{}}'` form was also exercised with an
# isolated, unauthenticated CLAUDE_CONFIG_DIR: it passed MCP parsing and reached
# the expected auth gate; malformed JSON was rejected as invalid MCP config.
#
# Differences from the sancta-core copy: runs as the `sancta` user under
# /var/lib/sancta on sancta-choir's LIVE ext4 root (NOT a disko LUKS root); the
# ~/.claude substrate is the ENCRYPTED SOUL VOLUME from ./soul-volume.nix
# (LUKS-on-loopback), not a whole-disk LUKS root.
#
# The Claude credential is loaded at runtime into a chmod-600 /run path (the
# openclaw.nix idiom — never via chat, never in the Nix store), and the worker
# runs as a dedicated unprivileged system user under systemd hardening.
{ config, pkgs, lib, claude-code ? null, ... }:

let
  cfg = config.services.sancta-worker;

  claudeCodePkg =
    if claude-code != null
    then claude-code.packages.${pkgs.system}.default
    else null;

  # Runtime path the credential is materialized into (chmod 600, tmpfs /run).
  # The agenix plaintext is copied here at ExecStartPre, then classified as an
  # API key or OAuth token without ever entering the Nix store.
  runtimeCredentialPath = "/run/sancta-worker/anthropic-credential";
  runtimeReadyPath = "/run/sancta-worker/ready";
  indexDir = "/var/lib/sancta/.claude/index";
  inboxPath = "${indexDir}/comm-inbox.jsonl";
  repliesPath = "${indexDir}/comm-replies.jsonl";
  # Claude Code keeps a conversation under the folder it was started in; Sancta's
  # own sessions start in projectDir.
  conversationPath = "/var/lib/sancta/.claude/projects/"
    + "${lib.replaceStrings [ "/" ] [ "-" ] projectDir}/${toString cfg.session}.jsonl";
  cursorPath = "${indexDir}/comm-worker-cursor.json";
  failurePath = "${indexDir}/comm-worker-failure.json";
  rateLimitPath = "${indexDir}/comm-rate-limit.json";
  projectAnchor = "/var/lib/sancta/project-anchor";
  projectDir = "/home/nixos";
  membraneSrc = ./membrane;

  relay = "${membraneSrc}/relay.mjs";
  # A path below Sancta's home without "." or ".." as a part of it.
  soulPath = "^/var/lib/sancta(/[.]?[A-Za-z0-9_-][A-Za-z0-9._-]*)+$";

  # ── Scoped journal export (replaces a host-wide systemd-journal grant) ──
  # An external review flagged that grant MEDIUM: systemd-journal group
  # membership reads sshd/tailscaled/EVERY unit's journal (the human's
  # presence patterns), far broader than "diagnose doctrine-guard". Instead:
  # a root oneshot exports ONLY the named units' journals to a directory
  # `sancta` can read (root:sancta 0640) — never a live group grant.
  journalExportDir = "/var/lib/sancta/journals";
  # Any unit added here hands its FULL 30-day journal to sancta at 0640.
  # Audit that the unit never logs secret material (tokens, credential-bearing
  # URLs, raw env contents) BEFORE adding it — this bypasses no redaction.
  exportUnits = [
    "sancta-doctrine-guard.service"
    # No separate "surfacer" unit exists in this repo today (verified via
    # `grep -rni surfacer`); add its real unit name here if/when one lands.
  ];
in
{
  options.services.sancta-worker = {
    enable = lib.mkEnableOption "sancta-choir live membrane and Claude worker";

    apiKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Path to the agenix-decrypted Claude credential (Anthropic API key or
        Claude Code OAuth token; e.g. `config.age.secrets.anthropic-api-key.path`).
        Loaded at runtime into a chmod-600 file under /run — NEVER placed in the
        Nix store, NEVER passed via chat. The runtime loader classifies the
        prefix and exports only the matching Claude environment variable.
      '';
    };

    # ── HIS-HAND DIALS (read-only-safe defaults) ───────────────────────────
    # These three are the operator's steering wheel. Defaults are deliberately
    # the SAFEST possible: read-only tools, a low budget cap, and NO session
    # (so the unit is inert until Alexandru names a real conversation).

    allowedTools = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # READ-ONLY default set — no Write/Edit/Bash/execution. Alexandru widens
      # this by hand only when a task needs it (and via the council/gate).
      default = [ "Read" "Grep" "Glob" ];
      example = [ "Read" "Grep" "Glob" ];
      description = ''
        HIS-HAND DIAL — the tools that exist for the worker (`--tools`, the
        structural built-in-tool whitelist). Default is strictly READ-ONLY
        (Read/Grep/Glob); an empty list disables all built-in tools. Where they
        may read is set by `readableFolders`. MCP tools are independently
        disabled with `--strict-mcp-config` and an empty MCP config. Anything
        mutating or executing must be added explicitly by Alexandru, and also
        needs a rule of its own in the arguments below.
      '';
    };

    readableFolders = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching soulPath);
      default = [ ];
      description = ''
        Folders the worker's tools may read, besides its empty working folder.
        Everything else is refused, because nobody is there to allow it.
      '';
    };

    maxBudgetUsd = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "1.00";
      example = "5.00";
      description = ''
        HIS-HAND DIAL — per-invocation USD budget cap. Rendered as
        `--max-budget-usd <cap>`. The flag was verified against the installed,
        flake-pinned Claude Code 2.1.215 on 2026-07-20. Set to null to omit it.
      '';
    };

    session = lib.mkOption {
      # The number becomes part of a file name.
      type = lib.types.nullOr (lib.types.strMatching "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$");
      default = null; # inert until set — the unit will not start without a session
      example = "00000000-0000-4000-8000-000000000000";
      description = ''
        HIS-HAND DIAL — number of the conversation whose texts the worker gives
        to every turn as data. It is read, never resumed or written. Default null
        keeps the worker INERT (ConditionPathExists on the session marker is
        never satisfied, so the unit is skipped) until Alexandru names a real
        conversation.
      '';
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = "claude-opus-5-6";
      description = "Model of the worker's turns, passed as `--model`.";
    };

    instructionsFile = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching soulPath);
      default = null;
      description = ''
        File on the soul volume with Sancta's standing instructions, given to
        every turn with `--append-system-prompt-file`. `--safe-mode` keeps
        CLAUDE.md, rules, memory and output styles out, so this is the only way
        for them. At most 40 000 bytes. Without it the page still answers, and
        the log says that it is missing.
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "sancta";
      description = "Unprivileged system user the Sancta worker runs as.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8743;
      description = "Loopback and Tailscale Serve HTTPS port for the membrane gateway.";
    };

    operatorLoginSha256 = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "^[a-f0-9]{64}$");
      default = null;
      description = ''
        SHA-256 of the lowercase Tailscale Serve user login authorized to use
        the membrane. The backend listens only on loopback and trusts Serve's
        anti-spoofed `Tailscale-User-Login` identity header. A live session
        requires this selector; tagged devices, which have no user header, are
        denied.
      '';
    };

    authSecretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Root-readable file containing the membrane HTTP Basic password.
        systemd copies it into sancta-membrane.service's private credential
        directory with `LoadCredential`; it must never point into the Nix store.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = claudeCodePkg != null;
        message = ''
          services.sancta-worker requires the claude-code flake input
          via specialArgs (inherit claude-code). See flake.nix.
        '';
      }
      {
        # Secure-by-construction: the key must come from agenix, never the store.
        assertion = cfg.apiKeyFile == null
          || !(lib.hasPrefix "/nix/store" (toString cfg.apiKeyFile));
        message = ''
          services.sancta-worker.apiKeyFile points into /nix/store
          (world-readable). Use an agenix secret path instead.
        '';
      }
      {
        assertion = cfg.authSecretFile == null
          || !(lib.hasPrefix "/nix/store" (toString cfg.authSecretFile));
        message = ''
          services.sancta-worker.authSecretFile points into /nix/store
          (world-readable). Use an agenix secret path instead.
        '';
      }
      {
        assertion = !(lib.any (folder: lib.any (lib.hasPrefix "${folder}/") [ conversationPath inboxPath ]) cfg.readableFolders);
        message = ''
          services.sancta-worker.readableFolders contains a folder that also
          holds the conversation file or the page's inbox.
        '';
      }
      {
        assertion = cfg.session == null || cfg.apiKeyFile != null;
        message = ''
          services.sancta-worker requires apiKeyFile when a live session is
          configured, so the relay cannot arm without a Claude credential.
        '';
      }
      {
        assertion = cfg.session == null
          || (cfg.operatorLoginSha256 != null && cfg.authSecretFile != null);
        message = ''
          services.sancta-worker requires operatorLoginSha256 and
          authSecretFile when a live session is configured, so the
          spend-capable gateway is neither tailnet-wide nor header-only.
        '';
      }
    ];

    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.user;
      home = "/var/lib/sancta";
      createHome = true;
      shell = pkgs.bash;
    };
    users.groups.${cfg.user} = { };

    systemd.services.sancta-worker = {
      description = "Sancta membrane inbox relay (claude -p)";
      # No `path` here, on purpose: the hooks of Sancta's own session are not for
      # these turns and must find no interpreter. Checked in tests/module-eval.nix.
      wantedBy = lib.optional (cfg.session != null) "multi-user.target";
      after = [
        "network-online.target"
        "tailscaled.service"
        # The soul volume (~/.claude) must be mounted before the worker starts
        # so the inbox and the replies land on encrypted storage, not the bare dir.
        "sancta-soul-mount.service"
      ];
      wants = [ "network-online.target" ];
      # Encryption integrity: pull in + order after the soul mount so an armed
      # worker never runs onto the bare (unencrypted) ~/.claude dir. (`after`
      # alone is only ordering; `requires` also brings the mount into the txn.)
      requires = [ "sancta-soul-mount.service" ];
      # INERT-BY-DEFAULT: the unit is skipped unless a session marker exists.
      # With session=null the guard points at a marker path that is NEVER
      # created (the literal ".__no-session__"), so even a manual `systemctl
      # start` is a no-op. Alexandru creates the marker
      # (`touch /var/lib/sancta/session/<name>`) only when he names a real
      # conversation — that arms the unit.
      unitConfig = {
        ConditionPathExists =
          if cfg.session == null
          then "/var/lib/sancta/session/.__no-session__"
          else "/var/lib/sancta/session/${cfg.session}";
        # Belt-and-suspenders: refuse to start unless the soul volume is actually
        # MOUNTED — otherwise the replies would land on the bare, unencrypted
        # dir, in plaintext. Derived from the
        # soul-volume option (not a duplicated literal) so an override of
        # mountPoint keeps this guard pointed at the real mount path.
        ConditionPathIsMountPoint = toString config.services.sancta-soul-volume.mountPoint;
      };

      environment = {
        # The program's own state is worth nothing after a turn. The relay gives
        # each turn a new home here (tmpfs, 0700, removed when the service stops),
        # away from Sancta's settings and login.
        SANCTA_STATE = "/run/sancta-worker";
        SANCTA_INBOX = inboxPath;
        SANCTA_INBOX_SKIP_HOOK = "1"; # This is the separate headless membrane consumer.
        SANCTA_REPLIES = repliesPath;
        SANCTA_CURSOR = cursorPath;
        SANCTA_FAILURE = failurePath;
        SANCTA_WORKER_READY = runtimeReadyPath;
        SANCTA_REQUIRE_CREDENTIAL = if cfg.apiKeyFile != null then "1" else "0";
        SANCTA_PROJECT_DIR = projectDir;
        SANCTA_CONVERSATION = conversationPath;
        SANCTA_INSTRUCTIONS = lib.mkIf (cfg.instructionsFile != null) cfg.instructionsFile;
        # Every turn is a new conversation, so the longer and dearer cache life
        # would never be used; five minutes cover the steps within one turn.
        FORCE_PROMPT_CACHING_5M = "1";
        CLAUDE_BIN = "${claudeCodePkg}/bin/claude";
        CLAUDE_ARGS_JSON = builtins.toJSON (
          [
            "-p"
            "--input-format"
            "stream-json"
            "--output-format"
            "stream-json"
            "--verbose"
            # Disable migrated hooks/plugins/connectors in this unattended,
            # credential-authenticated worker.
            "--safe-mode"
            "--strict-mcp-config"
            "--mcp-config"
            (builtins.toJSON { mcpServers = { }; })
            "--tools"
            (lib.concatStringsSep "," cfg.allowedTools)
            "--permission-mode"
            "default"
            # Refused in any case; said twice for the places that matter most.
            "--disallowedTools"
            (lib.concatStringsSep "," [
              "Read(//proc/**)"
              "Read(//run/**)"
              "Read(//var/lib/sancta/.claude/projects/*/*.jsonl)"
            ])
          ]
          # A Read rule also covers Grep and Glob.
          ++ lib.optionals (cfg.readableFolders != [ ]) [
            "--allowedTools"
            (lib.concatMapStringsSep "," (folder: "Read(/${folder}/**)") cfg.readableFolders)
          ]
          ++ [ "--no-session-persistence" "--model" cfg.model ]
          ++ lib.optionals (cfg.maxBudgetUsd != null) [ "--max-budget-usd" cfg.maxBudgetUsd ]
        );
      };

      serviceConfig = {
        Type = "simple";
        User = cfg.user;
        Group = cfg.user;
        WorkingDirectory = "/var/lib/sancta";
        RuntimeDirectory = "sancta-worker"; # creates /run/... (0700, tmpfs)
        RuntimeDirectoryMode = "0700";

        # ── Load the API key into a chmod-600 /run path (openclaw.nix idiom) ──
        # Never in the store, never via chat. Only runs when apiKeyFile is set.
        ExecStartPre = lib.optional (cfg.apiKeyFile != null) (
          pkgs.writeShellScript "sancta-load-key" ''
            set -euo pipefail
            install -m 0600 -o ${cfg.user} -g ${cfg.user} \
              "${toString cfg.apiKeyFile}" "${runtimeCredentialPath}"
          ''
        );

        ExecStart = pkgs.writeShellScript "sancta-worker-start" ''
          set -euo pipefail
          ${lib.optionalString (cfg.apiKeyFile != null) ''
            credential="$(cat ${runtimeCredentialPath})"
            rm -f ${runtimeCredentialPath}
            case "$credential" in
              sk-ant-api*) export ANTHROPIC_API_KEY="$credential" ;;
              sk-ant-oat*) export CLAUDE_CODE_OAUTH_TOKEN="$credential" ;;
              *) echo "unsupported Claude credential type" >&2; exit 1 ;;
            esac
            unset credential
          ''}
          exec ${pkgs.nodejs_22}/bin/node ${relay}
        '';

        # A refused or interrupted turn is reported on the page and is not tried
        # again. An answer that could not be stored retains the inbox cursor and
        # requires operator review: compare its offset with the committed reply
        # checkpoints before clearing the marker by hand; never auto-clear and
        # re-spend.
        Restart = "no";

        # ── systemd hardening (mirrors openclaw-service.nix) ─────────────────
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = "tmpfs";
        # Claude works in the /home/nixos project folder. Bind
        # only a dedicated empty anchor into this service's private namespace;
        # never create or change the real host login home.
        BindReadOnlyPaths = [ "${projectAnchor}:${projectDir}" ];
        PrivateTmp = true;
        PrivateDevices = true;
        # Inbox, replies, cursor and marker; nothing else is written there.
        ReadWritePaths = [ indexDir ];
        # Node.js/Claude Code needs JIT — no MemoryDenyWriteExecute.
      };
    };

    systemd.services.sancta-membrane = {
      description = "Sancta tailnet membrane gateway";
      wantedBy = lib.optional (cfg.session != null) "multi-user.target";
      after = [ "sancta-worker.service" ];
      # Keep history and status available after a one-shot worker failure. The
      # HTTP gateway rejects new messages unless the worker readiness file is
      # present, so this soft dependency cannot grow an unattended queue.
      wants = [
        "sancta-worker.service"
        "sancta-membrane-serve.service"
      ];
      unitConfig = {
        ConditionPathExists =
          if cfg.session == null
          then "/var/lib/sancta/session/.__no-session__"
          else "/var/lib/sancta/session/${cfg.session}";
        ConditionPathIsMountPoint = toString config.services.sancta-soul-volume.mountPoint;
      };
      environment = {
        HOME = "/var/lib/sancta";
        CLAUDE_CONFIG_DIR = "/var/lib/sancta/.claude";
        BIND = "127.0.0.1";
        PORT = toString cfg.port;
        SANCTA_INDEX_DIR = indexDir;
        SANCTA_MEMBRANE_PATH = "${membraneSrc}/bin/comm-membrane";
        SANCTA_WORKER_READY = runtimeReadyPath;
        SANCTA_FAILURE = failurePath;
        SANCTA_CURSOR = cursorPath;
        SANCTA_RATE_LIMIT_FILE = rateLimitPath;
        SANCTA_ALLOWED_LOGIN_SHA256 = if cfg.operatorLoginSha256 == null then "" else cfg.operatorLoginSha256;
        # Bound worst-case spend to three proceed-classified messages per
        # rolling day and never let more than one await the worker.
        SANCTA_RATE_LIMIT_MAX = "3";
        SANCTA_RATE_LIMIT_WINDOW_MS = "86400000";
        SANCTA_MAX_PENDING_PROCEED = "1";
      };
      path = [ pkgs.nodejs_22 ];
      serviceConfig = {
        Type = "simple";
        User = cfg.user;
        Group = cfg.user;
        WorkingDirectory = indexDir;
        ExecStart = "${pkgs.nodejs_22}/bin/node ${membraneSrc}/comm/server.mjs";
        Restart = "on-failure";
        RestartSec = 5;
        LoadCredential = lib.optional (cfg.authSecretFile != null) "membrane-auth:${toString cfg.authSecretFile}";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ReadWritePaths = [ indexDir ];
      };
    };

    systemd.services.sancta-membrane-serve = {
      description = "Authenticated Tailscale Serve HTTPS edge for the Sancta membrane";
      after = [
        "network-online.target"
        "tailscaled.service"
        "sancta-membrane.service"
      ];
      wants = [ "network-online.target" ];
      requires = [
        "tailscaled.service"
        "sancta-membrane.service"
      ];
      bindsTo = [ "sancta-membrane.service" ];
      partOf = [ "sancta-membrane.service" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = 150;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
      };

      script = ''
        set -euo pipefail

        timeout=60
        while ! ${pkgs.tailscale}/bin/tailscale status >/dev/null 2>&1; do
          timeout=$((timeout - 1))
          if [ "$timeout" -le 0 ]; then
            echo "ERROR: tailscaled not ready after 60 seconds" >&2
            exit 1
          fi
          sleep 1
        done

        timeout=60
        while ! ${pkgs.netcat}/bin/nc -z 127.0.0.1 ${toString cfg.port} 2>/dev/null; do
          timeout=$((timeout - 1))
          if [ "$timeout" -le 0 ]; then
            echo "ERROR: membrane not listening after 60 seconds" >&2
            exit 1
          fi
          sleep 1
        done

        if ! ${pkgs.tailscale}/bin/tailscale serve status 2>/dev/null \
          | ${pkgs.gnugrep}/bin/grep -qE "https?://.*:${toString cfg.port}( |$)"; then
          ${pkgs.tailscale}/bin/tailscale serve --bg --https ${toString cfg.port} \
            http://127.0.0.1:${toString cfg.port}
        fi
      '';

      preStop = ''
        ${pkgs.tailscale}/bin/tailscale serve --bg --https ${toString cfg.port} off || true
      '';
    };

    # ── Scoped journal export (the MEDIUM-finding fix) ─────────────────────
    # Runs as root — root already reads every journal, so no group grant is
    # needed. It exports ONLY exportUnits' journals, so sancta gains no read
    # access to sshd/tailscaled/anything else. Fires (a) on the guard's
    # failure, so an operator has evidence without live access to journalctl,
    # and (b) once at deploy (wantedBy multi-user.target below) so the FIRST
    # activation also dumps whatever history the persistent journal already
    # holds from past boots, not just future failures.
    systemd.services.sancta-journal-export = {
      description = "Export named units' journals for sancta (scoped, replaces systemd-journal group)";
      wantedBy = [ "multi-user.target" ];
      after = [ "sancta-soul-mount.service" ];
      serviceConfig = {
        Type = "oneshot";
        ReadWritePaths = [ journalExportDir ];
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        # ── Hardening raised to the sibling convention in
        # modules/services/sancta-doctrine-guard.nix:154-170 (security review,
        # WARNING). No CapabilityBoundingSet here: the sibling doesn't set one
        # either, and `journalctl` as root needs CAP_SYSLOG-adjacent access to
        # the journal files/socket that a minimal allow-list risks breaking —
        # left out rather than guessed at.
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        RestrictSUIDSGID = true;
        RestrictRealtime = true;
        LockPersonality = true;
        # journalctl + install/mkdir need no network at all.
        RestrictAddressFamilies = [ "AF_UNIX" ];
        SystemCallFilter = [ "@system-service" ];
      };
      script = ''
        set -euo pipefail
        install -d -m 0750 -o root -g ${cfg.user} ${journalExportDir}
        ${lib.concatMapStringsSep "\n" (unit: ''
          logfile="${journalExportDir}/${unit}.log"
          install -m 0640 -o root -g ${cfg.user} /dev/null "$logfile"
          ${pkgs.systemd}/bin/journalctl -u ${lib.escapeShellArg unit} --since '30 days ago' --no-pager > "$logfile"
        '') exportUnits}
      '';
    };

    # Wire the guard's failure to the exporter above. This is a list-typed
    # systemd option, so setting it here CONCATENATES with the
    # `onFailure = [ "sancta-soul-mirror-alert@%N.service" ]` already declared
    # in modules/services/sancta-doctrine-guard.nix — both fire, neither
    # replaces the other.
    systemd.services.sancta-doctrine-guard.onFailure = [ "sancta-journal-export.service" ];

    # State + substrate dirs on the existing ext4 root. NOTE: /var/lib/sancta
    # is created here; /var/lib/sancta/.claude is the MOUNT POINT for the
    # encrypted soul volume (owned there by ./soul-volume.nix). The tmpfiles
    # rule below only ensures the parent dir + session-marker dir exist; it does
    # NOT create .claude contents (those live on the encrypted volume, his-hand).
    systemd.tmpfiles.rules = [
      "d /var/lib/sancta 0700 ${cfg.user} ${cfg.user} -"
      # Source for the worker-only read-only bind at /home/nixos.
      "d ${projectAnchor} 0755 root root -"
      # Session-marker dir — presence of a marker file arms the inert unit.
      "d /var/lib/sancta/session 0700 ${cfg.user} ${cfg.user} -"
      # Scoped journal export target — root:sancta 0750 so only the exporter
      # (root) and sancta (read) can enter it. Files inside are 0640 root:sancta.
      "d ${journalExportDir} 0750 root ${cfg.user} -"
    ];
  };
}
