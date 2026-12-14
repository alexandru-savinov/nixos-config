# n8n Workflow Automation with Tailscale Access
#
# This module wraps the native NixOS n8n service with:
# - Agenix secret management for N8N_ENCRYPTION_KEY
# - Tailscale-only network access (no public internet)
# - SQLite storage (default, no PostgreSQL setup needed)
# - Security hardening (execution pruning, env access blocking, concurrency limits)
# - HTTPS via Tailscale Serve (automatic TLS certificates)
#
# Usage in host configuration:
#   services.n8n-tailscale = {
#     enable = true;
#     encryptionKeyFile = config.age.secrets.n8n-encryption-key.path;
#     tailscaleServe.enable = true;
#   };
#
# Access via Tailscale HTTPS: https://<hostname>.tail<hex>.ts.net:5678

{ config, pkgs, lib, self, ... }:

with lib;

let
  cfg = config.services.n8n-tailscale;

  # Python environment with genanki for APKG generation
  # Used by image-to-anki workflow to create Anki deck files
  pythonWithGenanki = pkgs.python3.withPackages (ps: [
    ps.genanki
    ps.pillow
  ]);

  # APKG generator script for n8n workflows
  # Uses self from flake to reference the script file
  generateApkgScript = pkgs.writeScriptBin "generate-apkg" ''
    #!${pythonWithGenanki}/bin/python3
    ${builtins.readFile "${self}/scripts/generate-apkg.py"}
  '';

  # n8n's root setup, run by its own unit (n8n-setup.service: root, HOME=/root, a fixed
  # PATH, no EnvironmentFile), never as a "+" step of n8n.service. It writes the env file
  # systemd loads for n8n into a root-owned directory and prepares the state directory
  # without root ever writing through a path n8n controls. Exposed read-only as
  # setupScript for the tests.
  # The shared secret reader (setup and workflow sync); see n8n-read-secret.nix.
  readSecret = import ./n8n-read-secret.nix { inherit pkgs; };
  # Tightens database.sqlite and its sidecars; see n8n-tighten-db.nix.
  tightenDb = import ./n8n-tighten-db.nix { inherit pkgs; };

  # n8n-admin's ExecStopPost: a failed admin step stops n8n. A oneshot stopped by
  # systemd mid-run (n8n restarted or stopped while it runs) ends with Result=signal and
  # status TERM: that is not a failure, and stopping n8n then would cancel its restart.
  # Every other result (exit-code, timeout, oom-kill, any other signal) stops n8n.
  adminFailedScript = pkgs.writeShellScript "n8n-admin-failed" ''
    if [[ "$SERVICE_RESULT" == success ]]; then exit 0; fi
    if [[ "$SERVICE_RESULT" == signal && "''${EXIT_STATUS:-}" == TERM ]]; then exit 0; fi
    echo "n8n-admin failed ($SERVICE_RESULT ''${EXIT_STATUS:-}); stopping n8n" >&2
    ${pkgs.systemd}/bin/systemctl stop --no-block n8n.service
  '';

  setupEnvScript = pkgs.writeShellScript "n8n-setup-env" ''
    set -euo pipefail

    # The runtime directory is root-owned (only root can create in /run), and is
    # re-asserted root:n8n 0750 before anything else.
    SETUP_DIR="/run/n8n-setup"
    if [[ -L "$SETUP_DIR" ]]; then
      echo "ERROR: $SETUP_DIR is a symlink; refusing to start" >&2
      exit 1
    fi
    install -d -m 0750 -o root -g n8n "$SETUP_DIR"
    # A credentials copy goes first, before any step that can fail: it is
    # installed again below only while credentialsFile is set.
    rm -f "$SETUP_DIR/credentials.json"

    # Commands run as n8n never inherit the env writer's descriptor (fd 3).
    as_n8n() { ${pkgs.util-linux}/bin/runuser -u n8n -- "$@" 3>&-; }
    # Secrets are read through the shared reader (workflow sync uses it too).
    read_secret() { ${readSecret} "$1"; }

    # Fresh install: the state directory does not exist until n8n.service starts,
    # and that waits for this unit. Root creates only the top directory, in the
    # root-owned /var/lib, owned by n8n.
    if [[ -L /var/lib/n8n ]]; then
      echo "ERROR: /var/lib/n8n is a symlink; refusing to start" >&2
      exit 1
    fi
    if [[ ! -e /var/lib/n8n ]]; then
      install -d -m 0700 -o n8n -g n8n /var/lib/n8n
    fi

    ENV_FILE="$SETUP_DIR/env"
    ENV_TMP=$(mktemp "$SETUP_DIR/env.XXXXXX")
    trap 'rm -f "$ENV_TMP"' EXIT
    exec 3> "$ENV_TMP"
    # Logged once per start: the descriptors a command run as n8n inherits.
    as_n8n ${pkgs.bash}/bin/sh -c 'echo "fd-probe: $(ls -l /proc/self/fd/ 2>/dev/null | ${pkgs.gawk}/bin/awk "NR>1 {print \$NF}" | tr "\n" " ")"'

    # Every path this setup touches in n8n's state directory must be a real
    # directory (or absent): a symlink or anything else stops the start.
    for p in /var/lib/n8n/.n8n /var/lib/n8n/.n8n/nodes /var/lib/n8n/anki-decks /var/lib/n8n/jobs /var/lib/n8n/cache; do
      if [[ -L "$p" ]] || { [[ -e "$p" ]] && [[ ! -d "$p" ]]; }; then
        echo "ERROR: $p is not a directory; refusing to start" >&2
        exit 1
      fi
    done

    # A managed directory, npm cache entry or database file an older setup left
    # root-owned goes back to n8n. tmpfiles cannot do this (unsafe path transition
    # under an n8n-owned dir). find -P never follows a link, and -execdir chown -h
    # changes each entry from inside its parent without dereferencing it.
    ${pkgs.findutils}/bin/find -P /var/lib/n8n -xdev -mindepth 1 -maxdepth 2 \( -path /var/lib/n8n/.n8n -o -path /var/lib/n8n/.n8n/nodes -o -path /var/lib/n8n/anki-decks -o -path /var/lib/n8n/jobs -o -path /var/lib/n8n/cache \) -type d -user root -execdir chown -h n8n:n8n {} +
    if [[ -d /var/lib/n8n/.n8n && ! -L /var/lib/n8n/.n8n ]]; then
      ${pkgs.findutils}/bin/find -P /var/lib/n8n/.n8n -xdev -mindepth 1 -maxdepth 1 -name 'database.sqlite*' -user root -execdir chown -h n8n:n8n {} +
    fi
    # n8n's persisted config is private; n8n itself tightens it.
    if [[ -e /var/lib/n8n/.n8n/config ]]; then
      as_n8n chmod 0600 /var/lib/n8n/.n8n/config
    fi
    # Upgrade-path modes: what an older generation left group- or world-accessible is
    # tightened on every start, as n8n (StateDirectoryMode and UMask cover only what is
    # created from now on). Regular files only: a link is never followed.
    if [[ -d /var/lib/n8n/.n8n && ! -L /var/lib/n8n/.n8n ]]; then
      as_n8n chmod 0700 /var/lib/n8n/.n8n
      as_n8n ${tightenDb} /var/lib/n8n/.n8n
    fi

    # Port configuration
    echo "N8N_PORT=${toString cfg.port}" >&3

    # Bind to localhost only - access is via Tailscale Serve (HTTPS)
    echo "N8N_LISTEN_ADDRESS=127.0.0.1" >&3

    # Privacy settings
    echo "N8N_DIAGNOSTICS_ENABLED=false" >&3
    echo "N8N_VERSION_NOTIFICATIONS_ENABLED=false" >&3

    # Security: disable public API by default (access via UI)
    echo "N8N_PUBLIC_API_DISABLED=true" >&3

    # Load secret files into environment variables
    ${concatMapStrings mkSecretEnvSnippet secretFileOptions}

    # The admin user is set by n8n-admin.service, after n8n has created its database.
    # A missing or empty password file still stops n8n here, before it starts.
    ${optionalString (cfg.adminPasswordFile != null) ''
      if [[ ! -f ${escapeShellArg (toString cfg.adminPasswordFile)} ]]; then
        echo "ERROR: Admin password file not found: ${toString cfg.adminPasswordFile}" >&2
        exit 1
      fi
      if [[ -z "$(cat ${escapeShellArg (toString cfg.adminPasswordFile)})" ]]; then
        echo "ERROR: Admin password file is empty: ${toString cfg.adminPasswordFile}" >&2
        exit 1
      fi
    ''}

    # Credentials file (if provided)
    ${optionalString (cfg.credentialsFile != null) ''
      if [[ ! -f "${cfg.credentialsFile}" ]]; then
        echo "ERROR: Credentials file not found: ${cfg.credentialsFile}" >&2
        exit 1
      fi
      # Validate JSON syntax before copying (fail fast)
      if ! ${pkgs.jq}/bin/jq empty "${cfg.credentialsFile}" 2>/dev/null; then
        echo "ERROR: Credentials file is not valid JSON: ${cfg.credentialsFile}" >&2
        exit 1
      fi
      # Copy into the root-owned runtime dir: readable by n8n, not writable
      install -m 0640 -o root -g n8n "${cfg.credentialsFile}" "$SETUP_DIR/credentials.json"
      echo "CREDENTIALS_OVERWRITE_DATA_FILE=$SETUP_DIR/credentials.json" >&3
      echo "Credentials file configured: $SETUP_DIR/credentials.json"
    ''}
    ${optionalString (cfg.credentialsFile == null) ''
      # No credentials configured: remove a copy left from an earlier configuration
      rm -f "$SETUP_DIR/credentials.json"
    ''}

    # Execution pruning settings
    echo "EXECUTIONS_DATA_PRUNE=${boolToString cfg.executionsPrune.enable}" >&3
    echo "EXECUTIONS_DATA_MAX_AGE=${toString cfg.executionsPrune.maxAge}" >&3
    echo "EXECUTIONS_DATA_PRUNE_MAX_COUNT=${toString cfg.executionsPrune.maxCount}" >&3

    # Security: Block env access in Code nodes
    echo "N8N_BLOCK_ENV_ACCESS_IN_NODE=${boolToString cfg.blockEnvAccessInCode}" >&3

    # Concurrency limit
    echo "N8N_CONCURRENCY_PRODUCTION_LIMIT=${toString cfg.concurrencyLimit}" >&3

    # Node.js built-ins allowed in Code nodes (typed option)
    ${optionalString (cfg.allowBuiltinModules != [ ]) ''
      echo "NODE_FUNCTION_ALLOW_BUILTIN=${concatStringsSep "," cfg.allowBuiltinModules}" >&3
    ''}

    # Extra environment variables (values escaped to prevent shell injection)
    ${concatStringsSep "\n" (mapAttrsToList (name: value: ''
      echo "${name}=${escapeShellArg value}" >&3
    '') cfg.extraEnvironment)}

    # Community packages - enable support (actual installation via REST API service)
    ${optionalString (cfg.communityPackages != []) ''
      echo "N8N_COMMUNITY_PACKAGES_ENABLED=true" >&3

      # The nodes directory for community packages is created by n8n itself
      # (never by root inside n8n's state directory), parent first.
      as_n8n install -d -m 0700 /var/lib/n8n/.n8n /var/lib/n8n/.n8n/nodes
    ''}

    # npm cache entries left root-owned go back to n8n, link-safe as above.
    if [[ -d "/var/lib/n8n/.npm" && ! -L "/var/lib/n8n/.npm" ]]; then
      ${pkgs.findutils}/bin/find -P /var/lib/n8n/.npm -xdev -user root -execdir chown -h n8n:n8n {} +
    fi

    # Create data directories under StateDirectory for persistence and security
    # anki-decks: APKG output for image-to-anki workflow
    # jobs: async workflow status tracking (cleaned by n8n-cleanup-jobs timer)
    # cache: generated image/audio cache for Anki (cleaned by n8n-cleanup-cache timer)
    # Made by n8n itself, private (no root write inside the state directory)
    for dir in /var/lib/n8n/anki-decks /var/lib/n8n/jobs /var/lib/n8n/cache; do
      if ! as_n8n install -d -m 0700 "$dir"; then
        echo "ERROR: Failed to create $dir" >&2
        exit 1
      fi
    done

    # Root-only (systemd reads it as root for n8n.service), then into place
    exec 3>&-
    chmod 600 "$ENV_TMP"
    mv -f "$ENV_TMP" "$ENV_FILE"
  '';

  # Secret file options that follow the same pattern: nullable path with Nix-store assertion
  secretFileOptions = [
    { attr = "encryptionKeyFile"; envVar = "N8N_ENCRYPTION_KEY"; label = "encryption key"; }
    { attr = "openrouterApiKeyFile"; envVar = "OPENROUTER_API_KEY"; label = "OpenRouter API key"; }
    { attr = "openaiApiKeyFile"; envVar = "OPENAI_API_KEY"; label = "OpenAI API key"; }
    { attr = "telegramBotTokenFile"; envVar = "TELEGRAM_BOT_TOKEN"; label = "Telegram bot token"; }
    { attr = "adminPasswordFile"; envVar = null; label = "admin password"; }
    { attr = "credentialsFile"; envVar = null; label = "credentials"; }
  ];

  # Generate a Nix-store assertion for a secret file option
  mkStoreAssertion = { attr, label, ... }: {
    assertion = cfg.${attr} == null ||
      !(hasPrefix "/nix/store" (toString cfg.${attr}));
    message = ''
      services.n8n-tailscale.${attr} points to the Nix store!
      Files in /nix/store are WORLD-READABLE. Your ${label} would be exposed.
      Use agenix instead.
    '';
  };

  # Generate shell script to read a secret file into an env var
  mkSecretEnvSnippet = { attr, envVar, label, ... }:
    optionalString (envVar != null && cfg.${attr} != null) ''
      if [[ ! -f "${cfg.${attr}}" ]]; then
        echo "ERROR: ${label} file not found: ${cfg.${attr}}" >&2
        exit 1
      fi
      _secret_val=$(read_secret "${cfg.${attr}}")
      if [[ -z "$_secret_val" ]]; then
        echo "ERROR: ${label} file is empty: ${cfg.${attr}}" >&2
        exit 1
      fi
      echo "${envVar}=$_secret_val" >&3
    '';
in
{
  options.services.n8n-tailscale = {
    adminFailedScript = mkOption {
      type = types.package;
      default = adminFailedScript;
      readOnly = true;
      internal = true;
      description = "n8n-admin's ExecStopPost (read by tests).";
    };

    readSecretScript = mkOption {
      type = types.package;
      default = readSecret;
      readOnly = true;
      internal = true;
      description = "The secret reader shared by the setup and workflow sync (read by tests).";
    };

    tightenDbScript = mkOption {
      type = types.package;
      default = tightenDb;
      readOnly = true;
      internal = true;
      description = "The setup's database-file tightening step (read by tests).";
    };

    setupScript = mkOption {
      type = types.package;
      default = setupEnvScript;
      readOnly = true;
      internal = true;
      description = "The root setup script of the n8n unit (read by tests).";
    };

    enable = mkEnableOption "n8n workflow automation with Tailscale access";

    port = mkOption {
      type = types.port;
      default = 5678;
      description = "Port for n8n web interface.";
    };

    encryptionKeyFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = "/run/secrets/n8n-encryption-key";
      description = ''
        Path to file containing N8N_ENCRYPTION_KEY.
        This key encrypts all credentials stored in n8n.
        Generate with: openssl rand -hex 32
        Use agenix for secret management.
        WARNING: If null, credentials will not be encrypted (insecure).
        ROTATION: changing this key makes existing stored credentials
        unreadable — follow docs/N8N-KEY-ROTATION.md (export/inventory
        first, swap key, wipe credentials_entity, re-enter/re-import).
      '';
    };

    openrouterApiKeyFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = literalExpression "config.age.secrets.openrouter-api-key.path";
      description = ''
        Path to file containing OpenRouter API key.
        This is injected as OPENROUTER_API_KEY environment variable.

        Workflows can reference it using the expression:
          Bearer {{ $env.OPENROUTER_API_KEY }}

        Use agenix for secret management:
          openrouterApiKeyFile = config.age.secrets.openrouter-api-key.path;
      '';
    };

    openaiApiKeyFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = literalExpression "config.age.secrets.openai-api-key.path";
      description = ''
        Path to file containing OpenAI API key.
        This is injected as OPENAI_API_KEY environment variable.

        Used by workflows requiring OpenAI services (e.g., TTS for pronunciation audio).
        Workflows can reference it using the expression:
          Bearer {{ $env.OPENAI_API_KEY }}

        Use agenix for secret management:
          openaiApiKeyFile = config.age.secrets.openai-api-key.path;
      '';
    };

    telegramBotTokenFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = literalExpression "config.age.secrets.telegram-bot-token.path";
      description = ''
        Path to file containing Telegram bot token.
        This is injected as TELEGRAM_BOT_TOKEN environment variable.

        Workflows can reference it using the expression:
          {{ $env.TELEGRAM_BOT_TOKEN }}

        Use agenix for secret management:
          telegramBotTokenFile = config.age.secrets.telegram-bot-token.path;
      '';
    };

    adminPasswordFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = literalExpression "config.age.secrets.n8n-admin-password.path";
      description = ''
        Path to file containing the n8n admin user password.
        Required for declarative community package installation via REST API.

        The admin user (admin@localhost.com) password is set on each service start.
        This enables the n8n-community-packages service to authenticate and
        install packages programmatically.

        Use agenix for secret management:
          adminPasswordFile = config.age.secrets.n8n-admin-password.path;
      '';
    };

    # ===================
    # Hardening Options
    # ===================

    executionsPrune = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable automatic pruning of old execution data.
          CRITICAL for SQLite: Without this, the database grows unbounded
          and will eventually fill up disk space.
        '';
      };

      maxAge = mkOption {
        type = types.int;
        default = 168;
        description = "Hours to keep execution data before pruning (default: 7 days).";
      };

      maxCount = mkOption {
        type = types.int;
        default = 1000;
        description = "Maximum number of executions to retain regardless of age.";
      };
    };

    blockEnvAccessInCode = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Block $env access in all n8n expression fields and Code nodes.
        WARNING: N8N_BLOCK_ENV_ACCESS_IN_NODE is all-or-nothing — it blocks
        $env everywhere (not just Code nodes), so workflows using {{ $env.X }}
        in HTTP Request headers will break. Migrate to n8n Credentials first.
        When disabled, secrets (API keys, encryption key) are readable via
        $env in Code nodes. Mitigated by workflowsDir (no user-created
        workflows) and systemd sandboxing of the n8n user.
      '';
    };

    concurrencyLimit = mkOption {
      type = types.int;
      default = 5;
      description = ''
        Maximum number of concurrent workflow executions.
        Set lower (e.g., 2) for resource-constrained hosts like Raspberry Pi.
        Set to -1 for unlimited (not recommended).
      '';
    };

    # ===================
    # Declarative Config Options
    # ===================

    credentialsFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = literalExpression "config.age.secrets.n8n-credentials.path";
      description = ''
        Path to JSON file containing n8n credential overwrites.
        The file is copied to /run/n8n-setup/credentials.json at startup.

        Format: { "credentialType": { "field": "value", ... }, ... }

        Common credential types:
          - httpHeaderAuth: { "name": "Header-Name", "value": "header-value" }
          - httpBasicAuth: { "user": "...", "password": "..." }
          - oAuth2Api: { "clientId": "...", "clientSecret": "..." }
          - slackApi: { "accessToken": "xoxb-..." }
          - telegramApi: { "accessToken": "123:ABC..." }

        SECURITY: Use agenix, NOT a file in the Nix store!
          credentialsFile = config.age.secrets.n8n-credentials.path;
      '';
    };

    workflows = mkOption {
      type = types.listOf types.path;
      default = [ ];
      example = literalExpression "[ ./workflows/backup.json ]";
      description = ''
        List of workflow JSON files to import on service startup.

        IMPORTANT: Each workflow JSON MUST have a stable "id" field!
        Without an ID, n8n generates a random one, causing duplicates on re-import.

        Workflows are imported as-is, including their "active" state.
        Set "active": true in JSON for scheduled/webhook workflows to run.

        Export from n8n UI: Menu → Download workflow.
      '';
    };

    workflowsDir = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = literalExpression "../../n8n-workflows";
      description = ''
        Directory containing workflow JSON files (*.json) to import.
        All JSON files in this directory are imported on startup.

        Same requirements as 'workflows': each file must have stable "id" field.
      '';
    };

    webhookHealthCheck = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "image-to-anki-ui";
      description = ''
        Webhook path to verify after workflow sync completes.

        n8n reports workflows as "activated" before webhooks are actually
        registered internally. This causes 404 errors if webhooks are hit
        immediately after n8n starts.

        Set this to a known webhook path (without /webhook/ prefix) to wait
        until that webhook responds before considering workflow sync complete.
        The health check polls the webhook with GET requests until it returns
        a non-404 response or times out after 60 seconds.
      '';
    };

    extraEnvironment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = literalExpression ''{ N8N_TEMPLATES_ENABLED = "false"; }'';
      description = ''
        Additional environment variables for n8n.
        Useful for enabling features not covered by this module.

        Example: Enable public API for external integrations:
          extraEnvironment.N8N_PUBLIC_API_DISABLED = "false";
      '';
    };

    allowBuiltinModules = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = literalExpression ''[ "fs" "path" "crypto" ]'';
      description = ''
        Node.js built-in modules usable inside n8n Code nodes (rendered as
        NODE_FUNCTION_ALLOW_BUILTIN). Type-safe, mergeable alternative to
        setting the raw variable via extraEnvironment.

        SECURITY: every module listed widens what workflow authors can do.
        "child_process" in particular allows arbitrary command execution as
        the n8n user (equivalent to the built-in Execute Command node; the
        n8n user is systemd-sandboxed). Keep this list minimal.
      '';
    };

    communityPackages = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "n8n-nodes-zip" "@n8n/n8n-nodes-langchain" ];
      description = ''
        List of n8n community packages to install from npm.
        These are installed on service start and available to workflows.

        Common packages:
          - n8n-nodes-zip: ZIP file creation/extraction
          - n8n-nodes-convert-image: Image format conversion

        Note: Packages are installed via npm in /var/lib/n8n/.n8n/nodes/

        LIMITATION: n8n 1.x expects packages installed via its internal
        package manager. Declaratively installed packages may trigger
        "missing packages" warnings. For best results, install community
        packages via n8n UI (Settings > Community nodes).
      '';
    };

    tailscaleServe = {
      enable = mkEnableOption "Tailscale Serve for HTTPS access";

      httpsPort = mkOption {
        type = types.port;
        default = 5678;
        description = "HTTPS port for Tailscale Serve to expose.";
      };
    };
  };

  config = mkIf cfg.enable {
    # Create static n8n user and group for consistent file ownership
    # This prevents SQLite database lock conflicts between n8n and n8n-workflow-sync services
    users.users.n8n = {
      isSystemUser = true;
      group = "n8n";
      description = "n8n workflow automation service user";
      home = "/var/lib/n8n";
      # Note: Don't use createHome - StateDirectory handles directory creation
    };

    users.groups.n8n = { };


    # Root-owned runtime directory for the env file systemd loads into the n8n units
    # (as root) and for the copied credentials; the service user may only read it.
    systemd.tmpfiles.rules = [ "d /run/n8n-setup 0750 root n8n -" ];

    # Security assertions: prevent secrets in Nix store and require encryption key
    assertions = map mkStoreAssertion secretFileOptions ++ [
      {
        assertion = cfg.encryptionKeyFile != null;
        message = ''
          services.n8n-tailscale.encryptionKeyFile must be set.
          Without it, n8n credentials are stored unencrypted in the database.
          Generate a key: openssl rand -hex 32
          Set it to an agenix secret path: config.age.secrets.n8n-encryption-key.path
        '';
      }
      {
        assertion = !(cfg.allowBuiltinModules != [ ] && cfg.extraEnvironment ? NODE_FUNCTION_ALLOW_BUILTIN);
        message = ''
          services.n8n-tailscale: NODE_FUNCTION_ALLOW_BUILTIN is set both via
          allowBuiltinModules and extraEnvironment — the duplicate env-file
          lines would silently shadow one another. Use allowBuiltinModules only.
        '';
      }
    ];

    # Enable native n8n service
    services.n8n = {
      enable = true;
      openFirewall = false; # We manage firewall ourselves for Tailscale
    };

    # Configure systemd service with environment variables. The root setup runs in
    # n8n-setup.service; every step of this unit runs as n8n.
    systemd.services.n8n = {
      # PartOf on the serve oneshot only propagates stop/restart, not a plain
      # start — n8n also `wants` the serve unit so HTTPS is reconfigured on
      # every n8n start (pattern from home-assistant.nix).
      wants = mkIf cfg.tailscaleServe.enable [ "tailscale-serve-n8n.service" ];
      serviceConfig = {
        # Use static n8n user instead of DynamicUser to ensure consistent file ownership
        # This prevents SQLite database lock conflicts with n8n-workflow-sync service
        DynamicUser = mkForce false; # Explicitly disable to ensure User/Group take effect
        User = "n8n";
        Group = "n8n";
        StateDirectory = "n8n";
        # The state directory and everything n8n writes in it are private to n8n.
        StateDirectoryMode = "0700";
        UMask = "0077";
        RuntimeDirectory = "n8n";
        RuntimeDirectoryMode = "0700";
        # Written by n8n-setup.service into the root-owned /run/n8n-setup (0750 root:n8n).
        # Every Exec step of this unit runs as n8n: there is no "+" step to load it as root.
        EnvironmentFile = "-/run/n8n-setup/env";
      };
      # The root setup runs first, in its own unit, on every start and restart of n8n.
      requires = [ "n8n-setup.service" ];
      # The setup unit carries this unit's configuration (its env file): a change to it
      # restarts n8n, as the old in-unit setup did.
      restartTriggers = [ setupEnvScript ];
      after = [ "n8n-setup.service" ];

      # Add nodejs and utilities to PATH for n8n's internal community package installer
      # n8n's package installer calls: npm pack, tar -xzf, and shell utilities
      # Also includes generate-apkg script for APKG deck generation in workflows
      path = [ pkgs.nodejs pkgs.gnutar pkgs.gzip pkgs.coreutils pkgs.bash generateApkgScript ];
    };

    # Separate service for workflow import, active state sync, and post-import restart.
    # Runs as root to issue systemctl restart; uses runuser for n8n CLI and sqlite3
    # commands to preserve database file ownership (see issue #127).
    # n8n's root setup in its own unit: no EnvironmentFile, HOME=/root and a fixed store
    # PATH, so nothing n8n writes (env file, rc files in its home) reaches root.
    # Not RemainAfterExit: n8n.service's Requires= runs it again on every (re)start.
    systemd.services.n8n-setup = {
      description = "n8n root setup (runtime env, state directory hand-back)";
      before = [ "n8n.service" ];
      environment.HOME = "/root";
      path = [ pkgs.coreutils pkgs.findutils pkgs.util-linux ];
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        UMask = "0077";
        ExecStart = setupEnvScript;
      };
    };

    # The admin user (adminPasswordFile), set after n8n has created its database: a fresh
    # install claims n8n's owner placeholder, an existing one gets its password updated.
    # Root only reads the password file; every database command runs as n8n.
    systemd.services.n8n-admin = mkIf (cfg.adminPasswordFile != null) {
      description = "n8n admin user from adminPasswordFile";
      # Runs only after a successful setup and a running n8n: a refused start never
      # reaches the database.
      requires = [ "n8n-setup.service" "n8n.service" ];
      after = [ "n8n-setup.service" "n8n.service" ];
      partOf = [ "n8n.service" ];
      wantedBy = [ "n8n.service" ];
      environment.HOME = "/root";
      path = [ pkgs.coreutils pkgs.util-linux pkgs.curl pkgs.jq ];
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        UMask = "0077";
        # Above the script's own deadline (270 s for every wait), so the script's error
        # is what ends a slow start, not systemd's timeout.
        TimeoutStartSec = "300";
        # A failed admin step stops n8n: it never keeps serving with an unset or stale
        # admin password. A stop requested by systemd mid-run (Result=signal, status
        # TERM) is not a failure; see adminFailedScript.
        ExecStopPost = "${adminFailedScript}";
      };
      script = ''
        set -euo pipefail
        as_n8n() { ${pkgs.util-linux}/bin/runuser -u n8n -- "$@"; }
        # Waits up to 15 s for a write lock held by n8n instead of failing at once.
        sq() { as_n8n ${pkgs.sqlite}/bin/sqlite3 -batch -init /dev/null -cmd '.timeout 15000' "$DB_PATH" "$@"; }

        if [[ ! -f "${toString cfg.adminPasswordFile}" ]]; then
          echo "ERROR: Admin password file not found: ${toString cfg.adminPasswordFile}" >&2
          exit 1
        fi
        # The password is the file's value trimmed once (the shared reader, which fails on
        # an empty or blank file); owner setup and the hash both use this value.
        if ! ADMIN_PASSWORD=$(${readSecret} "${toString cfg.adminPasswordFile}"); then
          echo "ERROR: Admin password file is empty: ${toString cfg.adminPasswordFile}" >&2
          exit 1
        fi
        ADMIN_HASH=$(printf '%s' "$ADMIN_PASSWORD" | ${pkgs.python3.withPackages (ps: [ ps.bcrypt ])}/bin/python3 -c "
        import bcrypt, sys
        print(bcrypt.hashpw(sys.stdin.buffer.read(), bcrypt.gensalt(10)).decode())
        ")

        # One deadline for every wait below (database, healthz, owner setup), inside
        # TimeoutStartSec. A slow first start is normal on small hosts.
        deadline=$((SECONDS + 270))

        # Wait for n8n to create its database and its owner row (placeholder or admin).
        DB_PATH="/var/lib/n8n/.n8n/database.sqlite"
        ready=no
        while (( SECONDS < deadline )); do
          if [[ -f "$DB_PATH" ]]; then
            n=$(sq "SELECT COUNT(*) FROM user WHERE email='admin@localhost.com' OR (roleSlug='global:owner' AND email IS NULL);" 2>/dev/null || true)
            if [[ "$n" =~ ^[1-9][0-9]*$ ]]; then ready=yes; break; fi
          fi
          sleep 2
        done
        if [[ "$ready" != yes ]]; then
          echo "ERROR: n8n's owner row did not appear before the deadline (270 s)" >&2
          exit 1
        fi

        # Counts are plain numbers only: never evaluated as arithmetic.
        ADMIN_EXISTS=$(sq "SELECT COUNT(*) FROM user WHERE email='admin@localhost.com';")
        if [[ ! "$ADMIN_EXISTS" =~ ^[0-9]+$ ]]; then
          echo "ERROR: unexpected admin user count from the database" >&2
          exit 1
        fi
        if [[ "$ADMIN_EXISTS" == "0" ]]; then
          # A fresh install: complete n8n's own owner setup, which also records that the
          # owner is set up (in its database and in memory), so the setup endpoint closes.
          # The password goes in on stdin, never in argv.
          # REST routes register after healthz, which can take minutes on a first start:
          # retry until the deadline. Every request has its own time limit.
          until curl -sf --max-time 10 http://127.0.0.1:${toString cfg.port}/healthz >/dev/null; do
            if (( SECONDS >= deadline )); then
              echo "ERROR: n8n healthz did not answer before the deadline (270 s)" >&2
              exit 1
            fi
            sleep 2
          done
          RESPONSE=""
          CODE=""
          while (( SECONDS < deadline )); do
            OUT=$(printf '%s' "$ADMIN_PASSWORD" | jq -Rs '{email: "admin@localhost.com", firstName: "Admin", lastName: "User", password: .}' \
              | curl -s --max-time 10 -w '\n%{http_code}' -X POST -H "Content-Type: application/json" -d @- http://127.0.0.1:${toString cfg.port}/rest/owner/setup || true)
            CODE=''${OUT##*$'\n'}
            RESPONSE=''${OUT%$'\n'*}
            # 200 with the new user's id: done. 400: refused (password policy, or an owner
            # already set up); a retry would not change it. Anything else, including a 200
            # without an id while n8n is still migrating: routes not up yet, retry.
            if [[ "$CODE" == 200 ]] && printf '%s' "$RESPONSE" | jq -e '.data.id' >/dev/null 2>&1; then break; fi
            if [[ "$CODE" == 400 ]]; then break; fi
            sleep 2
          done
          if ! printf '%s' "$RESPONSE" | jq -e '.data.id' >/dev/null 2>&1; then
            echo "ERROR: n8n owner setup failed (last HTTP code ''${CODE:-none}): $(printf '%s' "$RESPONSE" | jq -r '.message // "no message"' 2>/dev/null | head -c 200)" >&2
            exit 1
          fi
          echo "Set up the n8n owner: admin@localhost.com"
        else
          sq "UPDATE user SET password='$ADMIN_HASH', updatedAt=datetime('now') WHERE email='admin@localhost.com';"
          echo "Updated the admin user password"
        fi
      '';
    };

    systemd.services.n8n-workflow-sync = mkIf (cfg.workflows != [ ] || cfg.workflowsDir != null) {
      description = "Import n8n workflows and sync active states";
      after = [ "n8n.service" ];
      # Use wants (not requires) so restarting n8n mid-script doesn't kill this unit
      wants = [ "n8n.service" ];
      wantedBy = [ "multi-user.target" ];

      # Run as root so we can restart n8n after import (required for webhook registration).
      # n8n CLI and sqlite3 commands use runuser to execute as the n8n user,
      # preventing database ownership conflicts (see issue #127).
      # No EnvironmentFile: this unit runs as root. The n8n CLI it runs (as n8n) needs only
      # the encryption key, read from encryptionKeyFile and exported (never in argv).
      serviceConfig = {
        Type = "oneshot";
        # Security hardening compatible with root + systemctl restart
        ProtectHome = true;
        PrivateTmp = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
      };

      # n8n needs N8N_USER_FOLDER to know where config/database is stored
      # Without this, it defaults to $HOME/.n8n which may not be writable
      # Note: n8n creates .n8n subdirectory inside N8N_USER_FOLDER
      environment = {
        N8N_USER_FOLDER = "/var/lib/n8n";
        # The service gets these from its env file, which this unit does not load.
        N8N_DIAGNOSTICS_ENABLED = "false";
        N8N_VERSION_NOTIFICATIONS_ENABLED = "false";
      };

      path = [ pkgs.curl pkgs.jq pkgs.sqlite pkgs.n8n pkgs.systemd pkgs.util-linux ];

      script = ''
        set -euo pipefail

        # The CLI needs the same encryption key as the service. It comes from the key file
        # itself (root-owned, outside anything n8n can write), trimmed exactly as the
        # setup trims it for the service, and is exported for runuser to pass on.
        N8N_ENCRYPTION_KEY=$(${readSecret} ${escapeShellArg (toString cfg.encryptionKeyFile)})
        if [[ -z "$N8N_ENCRYPTION_KEY" ]]; then
          echo "ERROR: empty encryption key; refusing to run the n8n CLI" >&2
          exit 1
        fi
        export N8N_ENCRYPTION_KEY

        wait_for_n8n() {
          local label="$1"
          echo "Waiting for n8n to be ready ($label)..."
          local remaining=120
          while ! curl -sf http://127.0.0.1:${toString cfg.port}/healthz >/dev/null 2>&1; do
            if curl -sf http://127.0.0.1:${toString cfg.port}/ >/dev/null 2>&1; then
              break
            fi
            # Fail fast if n8n crashed instead of waiting the full timeout
            if ! systemctl is-active --quiet n8n.service 2>/dev/null; then
              echo "ERROR: n8n.service is not active ($label)" >&2
              echo "  Check: journalctl -u n8n -n 50" >&2
              exit 1
            fi
            remaining=$((remaining - 1))
            if [ $remaining -le 0 ]; then
              echo "ERROR: n8n not ready after 120s ($label)" >&2
              exit 1
            fi
            sleep 1
          done
          # Extra delay for full initialization (webhook registration is async)
          sleep 5
        }

        wait_for_n8n "initial startup"

        echo "Importing declarative workflows..."
        import_failed=0
        import_ok=0
        import_err=0

        # Import individual workflow files
        ${concatMapStringsSep "\n" (wf: ''
          echo "  Importing: $(basename "${wf}")"
          if ! import_output=$(runuser -u n8n -- n8n import:workflow --input="${wf}" 2>&1); then
            echo "  ERROR: Failed to import ${wf}" >&2
            echo "    n8n output: $import_output" >&2
            import_failed=1
            import_err=$((import_err + 1))
          else
            import_ok=$((import_ok + 1))
          fi
        '') cfg.workflows}

        # Import all workflows from directory
        ${optionalString (cfg.workflowsDir != null) ''
          for wf in ${cfg.workflowsDir}/*.json; do
            if [ -f "$wf" ]; then
              echo "  Importing: $(basename "$wf")"
              if ! import_output=$(runuser -u n8n -- n8n import:workflow --input="$wf" 2>&1); then
                echo "  ERROR: Failed to import $wf" >&2
                echo "    n8n output: $import_output" >&2
                import_failed=1
                import_err=$((import_err + 1))
              else
                import_ok=$((import_ok + 1))
              fi
            fi
          done
        ''}

        if [ "$import_failed" -eq 1 ]; then
          echo "WARNING: $import_err workflow(s) failed to import, $import_ok succeeded" >&2
          echo "  Continuing with remaining workflows..."
        else
          echo "Workflow import complete: $import_ok workflow(s) imported successfully"
        fi

        # Sync active state from JSON files to database
        # n8n import doesn't update active state of existing workflows
        echo "Syncing workflow active states..."
        DB_PATH="/var/lib/n8n/.n8n/database.sqlite"
        sync_count=0

        sync_active_state() {
          local wf_file="$1"
          local wf_id wf_active

          # Extract id and active from JSON
          wf_id=$(jq -r '.id // empty' "$wf_file")
          wf_active=$(jq -r '.active // false' "$wf_file")

          if [ -z "$wf_id" ]; then
            echo "  WARNING: No id in $wf_file, skipping active sync"
            return
          fi

          # Update database as n8n user to preserve file ownership.
          # When activating, also set activeVersionId = versionId so n8n recognises
          # the workflow as properly activated on startup.  n8n checks activeVersionId
          # IS NOT NULL when deciding which workflows to activate; without this the
          # workflow remains in the DB as active=1 but is silently skipped at boot.
          # When deactivating, clear activeVersionId back to NULL.
          if [ "$wf_active" = "true" ]; then
            runuser -u n8n -- sqlite3 -batch -init /dev/null "$DB_PATH" \
              "UPDATE workflow_entity SET active=1, activeVersionId=versionId WHERE id='$wf_id';"
          else
            runuser -u n8n -- sqlite3 -batch -init /dev/null "$DB_PATH" \
              "UPDATE workflow_entity SET active=0, activeVersionId=NULL WHERE id='$wf_id';"
          fi
          echo "  Set $wf_id active=$wf_active"
          sync_count=$((sync_count + 1))
        }

        # Sync individual workflow files
        ${concatMapStringsSep "\n" (wf: ''
          sync_active_state "${wf}"
        '') cfg.workflows}

        # Sync all workflows from directory
        ${optionalString (cfg.workflowsDir != null) ''
          for wf in ${cfg.workflowsDir}/*.json; do
            if [ -f "$wf" ]; then
              sync_active_state "$wf"
            fi
          done
        ''}

        echo "Workflow active state sync complete: $sync_count workflow(s) synced"

        # Restart n8n to register webhooks for imported workflows.
        # The n8n CLI import writes to the database but does NOT register webhooks
        # in n8n's in-memory router. Only a restart triggers the startup activation
        # path that properly populates the webhook_entity table and in-memory registry.
        # See: https://github.com/n8n-io/n8n/issues/2155
        echo "Restarting n8n to register imported webhooks..."
        systemctl restart n8n.service
        wait_for_n8n "post-import restart"

        ${optionalString (cfg.webhookHealthCheck != null) ''
          # Verify webhooks are actually registered after restart
          echo "Verifying webhook registration for: ${cfg.webhookHealthCheck}"
          webhook_timeout=60
          webhook_ready=0
          while [ $webhook_timeout -gt 0 ]; do
            # Omit -f: with -f, curl exits non-zero on 4xx and the command substitution
            # captures both the %{http_code} output and the appended "|| echo 000",
            # yielding "404000" instead of "404" so the != "404" check never matches.
            # Without -f, curl exits 0 for any HTTP-level response (4xx included) so
            # %{http_code} gives the real code.  Transport failures (connection refused)
            # produce "000" from %{http_code} directly; the empty-string guard below is
            # belt-and-suspenders for edge cases where curl emits no output at all.
            http_code=$(curl -s -o /dev/null -w "%{http_code}" \
              "http://127.0.0.1:${toString cfg.port}/webhook/${cfg.webhookHealthCheck}" 2>/dev/null)
            [ -z "$http_code" ] && http_code="000"
            if [ "$http_code" != "404" ] && [ "$http_code" != "000" ]; then
              echo "Webhook health check passed (HTTP $http_code) after $((60 - webhook_timeout))s"
              webhook_ready=1
              break
            fi
            webhook_timeout=$((webhook_timeout - 1))
            sleep 1
          done

          if [ $webhook_ready -eq 0 ]; then
            echo "ERROR: Webhook ${cfg.webhookHealthCheck} not ready after 60s (still returning 404)" >&2
            echo "  n8n was restarted to register webhooks but registration failed." >&2
            echo "  Check: journalctl -u n8n for activation errors" >&2
            exit 1
          fi
        ''}
      '';
    };

    # Tailscale Serve configuration for HTTPS access
    systemd.services.tailscale-serve-n8n = mkIf cfg.tailscaleServe.enable {
      description = "Configure Tailscale Serve for n8n HTTPS access";
      after = [
        "network-online.target"
        "tailscaled.service"
        "n8n.service"
      ];
      wants = [ "network-online.target" ];
      requires = [
        "tailscaled.service"
        "n8n.service"
      ];
      wantedBy = [ "multi-user.target" ];
      # PartOf ensures this service restarts when n8n restarts
      # Without this, Requires= only stops this service but doesn't restart it
      partOf = [ "n8n.service" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Wait loops below total up to 120s (60s tailscaled + 60s n8n); the
        # rpi5 host default of 90s would SIGTERM the oneshot mid-loop.
        TimeoutStartSec = 150;
        # tailscaled can take >60s to come up after an unclean boot (rpi5,
        # 2026-10-27 01:20): instead of staying failed until someone looks, retry.
        Restart = "on-failure";
        RestartSec = "30s";
      };

      script = ''
        # Wait for tailscaled to be ready (timeout: 60 seconds)
        timeout=60
        while ! ${pkgs.tailscale}/bin/tailscale status &>/dev/null; do
          timeout=$((timeout - 1))
          if [ $timeout -le 0 ]; then
            echo "ERROR: tailscaled not ready after 60 seconds"
            exit 1
          fi
          sleep 1
        done

        # Wait for n8n to be listening (timeout: 60 seconds)
        # The 'after' directive only waits for service start, not port availability
        timeout=60
        while ! ${pkgs.netcat}/bin/nc -z 127.0.0.1 ${toString cfg.port} 2>/dev/null; do
          timeout=$((timeout - 1))
          if [ $timeout -le 0 ]; then
            echo "ERROR: n8n not listening on port ${toString cfg.port} after 60 seconds"
            exit 1
          fi
          sleep 1
        done

        # Check if serve is already configured for this port
        if ! ${pkgs.tailscale}/bin/tailscale serve status 2>/dev/null | grep -q "https:${toString cfg.tailscaleServe.httpsPort}"; then
          echo "Configuring Tailscale Serve for n8n..."
          ${pkgs.tailscale}/bin/tailscale serve --bg --https ${toString cfg.tailscaleServe.httpsPort} http://127.0.0.1:${toString cfg.port}
        else
          echo "Tailscale Serve already configured for n8n"
        fi
      '';

      preStop = ''
        echo "Removing Tailscale Serve configuration for n8n..."
        ${pkgs.tailscale}/bin/tailscale serve --bg --https ${toString cfg.tailscaleServe.httpsPort} off || true
      '';
    };

    # Job cleanup timer - removes old job status directories to prevent disk exhaustion
    # Jobs older than 7 days are automatically deleted
    systemd.timers.n8n-cleanup-jobs = {
      description = "Clean up old n8n job status directories";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true; # Run immediately if missed (e.g., system was off)
      };
    };

    systemd.services.n8n-cleanup-jobs = {
      description = "Remove n8n job directories older than 7 days";
      serviceConfig = {
        Type = "oneshot";
        User = "n8n";
        Group = "n8n";
      };
      script = ''
        JOBS_DIR="/var/lib/n8n/jobs"
        if [ -d "$JOBS_DIR" ]; then
          echo "Cleaning up job directories older than 7 days..."
          ${pkgs.findutils}/bin/find "$JOBS_DIR" -mindepth 1 -maxdepth 1 -type d -mtime +7 -exec rm -rf {} + || true
          echo "Job cleanup complete"
        fi
      '';
    };

    # Cache cleanup timer - removes old cached images/audio to prevent disk exhaustion
    # Cache files older than 30 days are automatically deleted
    systemd.timers.n8n-cleanup-cache = {
      description = "Clean up old n8n cache files";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true; # Run immediately if missed (e.g., system was off)
      };
    };

    systemd.services.n8n-cleanup-cache = {
      description = "Remove n8n cache files older than 30 days";
      serviceConfig = {
        Type = "oneshot";
        User = "n8n";
        Group = "n8n";
      };
      script = ''
        CACHE_DIR="/var/lib/n8n/cache"
        if [ -d "$CACHE_DIR" ]; then
          echo "Cleaning up cache files older than 30 days..."
          ${pkgs.findutils}/bin/find "$CACHE_DIR" -type f -mtime +30 -delete || true
          echo "Cache cleanup complete"
        fi
      '';
    };

    # Community packages installation via REST API
    # Requires adminPasswordFile to authenticate with n8n
    systemd.services.n8n-community-packages = mkIf (cfg.communityPackages != [ ] && cfg.adminPasswordFile != null) {
      description = "Install n8n community packages via REST API";
      after = [ "n8n.service" ];
      requires = [ "n8n.service" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Run as root to read password file and restart n8n
        # ~180s of internal wait-loops (healthz + login retries); raise above
        # the 90s host default so it is not SIGTERM'd mid-install.
        TimeoutStartSec = 200;
      };

      path = [ pkgs.curl pkgs.jq ];

      script = ''
        set -euo pipefail

        N8N_URL="http://127.0.0.1:${toString cfg.port}"
        COOKIE_JAR="/tmp/n8n-community-packages-cookies.$$"
        trap "rm -f $COOKIE_JAR" EXIT

        # Read admin password
        ADMIN_PASSWORD=$(cat "${cfg.adminPasswordFile}")

        # Wait for n8n to be ready
        echo "Waiting for n8n to be ready..."
        timeout=120
        while ! curl -sf "$N8N_URL/healthz" >/dev/null 2>&1; do
          timeout=$((timeout - 1))
          if [ $timeout -le 0 ]; then
            echo "ERROR: n8n not ready after 120 seconds"
            exit 1
          fi
          sleep 1
        done

        # Login with retries — REST API routes register after healthz
        echo "Authenticating with n8n..."
        login_attempts=0
        max_login_attempts=30
        while true; do
          LOGIN_RESPONSE=$(printf '{"emailOrLdapLoginId":"admin@localhost.com","password":"%s"}' "$ADMIN_PASSWORD" | \
            curl -s -c "$COOKIE_JAR" -b "$COOKIE_JAR" \
            -X POST \
            -H "Content-Type: application/json" \
            -d @- \
            "$N8N_URL/rest/login" 2>&1)

          if echo "$LOGIN_RESPONSE" | jq -e '.data.id' >/dev/null 2>&1; then
            break
          fi

          login_attempts=$((login_attempts + 1))
          if [ $login_attempts -ge $max_login_attempts ]; then
            echo "ERROR: Failed to authenticate with n8n after $max_login_attempts attempts"
            echo "Response: $LOGIN_RESPONSE"
            exit 1
          fi
          echo "REST API not ready yet, retrying in 2s... (attempt $login_attempts/$max_login_attempts)"
          sleep 2
        done
        echo "Authentication successful"

        # Get currently installed packages
        echo "Checking installed packages..."
        INSTALLED_RESPONSE=$(curl -s -c "$COOKIE_JAR" -b "$COOKIE_JAR" \
          "$N8N_URL/rest/community-packages" 2>&1)

        INSTALLED_PACKAGES=$(echo "$INSTALLED_RESPONSE" | jq -r '.data[].packageName // empty' 2>/dev/null || echo "")

        # Install missing packages
        PACKAGES_INSTALLED=0
        for pkg in ${concatStringsSep " " cfg.communityPackages}; do
          if echo "$INSTALLED_PACKAGES" | grep -qx "$pkg"; then
            echo "Package $pkg already installed"
          else
            echo "Installing package: $pkg"
            INSTALL_RESPONSE=$(curl -s -c "$COOKIE_JAR" -b "$COOKIE_JAR" \
              -X POST \
              -H "Content-Type: application/json" \
              -d "{\"name\":\"$pkg\"}" \
              "$N8N_URL/rest/community-packages" 2>&1)

            if echo "$INSTALL_RESPONSE" | jq -e '.data.packageName' >/dev/null 2>&1; then
              echo "Successfully installed: $pkg"
              PACKAGES_INSTALLED=1
            else
              echo "WARNING: Failed to install $pkg"
              echo "Response: $INSTALL_RESPONSE"
            fi
          fi
        done

        # Restart n8n if packages were installed (to load new nodes)
        if [ "$PACKAGES_INSTALLED" -eq 1 ]; then
          echo "Restarting n8n to load new community packages..."
          ${pkgs.systemd}/bin/systemctl restart n8n.service
          echo "n8n restarted"
        fi

        echo "Community packages installation complete"
      '';
    };

    # Access n8n via Tailscale HTTPS (requires tailscaleServe.enable = true):
    #   https://<hostname>.<tailnet>.ts.net:5678
    # Service binds to localhost only for security - no direct network access possible
  };
}
