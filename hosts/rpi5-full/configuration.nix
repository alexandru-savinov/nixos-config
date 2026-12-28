# Raspberry Pi 5 Full Configuration
# Extends the minimal rpi5 config with all services (Open-WebUI, n8n, Gatus, Qdrant)
#
# IMPORTANT: This configuration should only be built NATIVELY on the RPi5.
# Do NOT use this for SD image builds - chromadb fails under QEMU emulation.
#
# Build SD image with minimal config:
#   nix build .#images.rpi5-sd-image
#
# After first boot, rebuild natively with full services:
#   sudo nixos-rebuild switch --flake .#rpi5-full (only after the Pi cache gate: `docs/rpi5-switch-cache-check.md`)

{ config
, pkgs
, lib
, self
, ...
}:

let
  secret = name: config.age.secrets.${name}.path;
  openaiApiKeyPath = secret "openai-api-key";
  vigilDashboard = import ../../modules/services/vigil-gatus-endpoints.nix { inherit lib; };
  # sancta-choir's studio-n8n gate: the shared fact module
  # hosts/sancta-choir/studio-n8n-gate.nix (imported below), which choir's
  # own enable reads too — one flip, both hosts. Never cross-evaluate the
  # sibling nixosConfiguration here: every rpi5-full build would then depend
  # on choir's whole module tree evaluating.
  choirStudioN8n = config.sancta.studio.n8n.onChoir;

  # Gatus endpoint helpers — reduce boilerplate across monitored services
  httpEndpoint = group: name: url: {
    inherit name group url;
    interval = "1m";
    conditions = [ "[STATUS] == 200" ];
  };

  # Native body checks keep failure values out of Gatus history. Vigil's
  # allowlisted diagnostic rows continue to resolve their safe fixed text.
  nativeHttpEndpoint = group: name: url: conditions:
    (httpEndpoint group name url) // {
      conditions = [ "[STATUS] == 200" ] ++ conditions;
      ui.dont-resolve-failed-conditions = true;
    };

  remoteHttpEndpoint = group: name: url: {
    inherit name group url;
    interval = "1m";
    conditions = [
      "[STATUS] == 200"
      "[RESPONSE_TIME] < 5000" # 5s threshold for Tailscale routing latency
    ];
  };

  icmpEndpoint = group: name: url: {
    inherit name group url;
    interval = "30s";
    conditions = [ "[CONNECTED] == true" ];
  };
in
{
  imports = [
    # Import the base rpi5 configuration
    ../rpi5/configuration.nix

    # Already inherited via ../rpi5/configuration.nix above — named
    # explicitly too (NixOS dedups modules by file path, so this is not a
    # double-import) so this host's cache-trust guard doesn't depend on
    # staying wired only through rpi5's import list.
    ../../modules/system/cache-trust.nix # trusted-public-keys allow-list (sq099)

    ../../modules/services/codex.nix
    ../../modules/services/host-github-credential.nix
    ../../modules/services/kindle-stub
    ../../modules/services/vigil.nix
    ../../modules/services/vigil-units-stamp.nix
    ./rpi5-serve.nix
    ./unifi-syslog.nix
    ../sancta-choir/studio-n8n-gate.nix # shared fact: is choir's studio n8n on (sq085)

    # Open-WebUI and Qdrant disabled — too heavy for RPi5 right now
    # ../../modules/system/open-webui-arm-fix.nix
    # ../../modules/services/open-webui.nix
    # ../../modules/services/qdrant.nix # External vector DB for RAG on ARM

    # Additional services for full deployment
    ../../modules/services/n8n.nix
    ../../modules/services/gatus.nix # Declarative status monitoring
    ../../modules/services/nixframe.nix # Digital photo frame (auto-detects HDMI output)
    ../../modules/services/backup-pull.nix # Pull backups from sancta-claw
    ../../modules/services/sancta-self-backup.nix # Durable weekly self-backup (dual-recipient age, off-device)
    ./soul-mirror-pull.nix # pulls choir's encrypted soul vault over tailnet TCP 2222
    ../../modules/services/home-assistant.nix # Home Assistant with Tailscale Serve
    ../../modules/services/advisory-check.nix # daily check against published advisories
    ../../modules/services/home-assistant-mcp-claude.nix # hass-mcp for Claude Code
    ../../modules/system/nix-ld.nix # runtime loader so uvx-spawned hass-mcp interpreter can run
    ../../modules/system/ssh-hardened.nix
    ../../modules/services/shared-memory/shared-memory.nix # fleet shared-memory commons
    ../../modules/services/sancta-heartbeat-tick.nix # sandboxed decoupled heartbeat
    ../../modules/services/sancta-gallery.nix # Galeria static viewer, publish gate always on
  ];

  # Sancta sandboxed decoupled heartbeat — ~30-min cognitive tick that
  # survives session death/reboots. Dedicated sancta-tick user + full systemd
  # sandbox; self-suppresses ("no-auth") until the OAuth token file below is
  # placed by hand (off-git, off-store, chmod 600):
  #   claude setup-token   # mint a long-lived token where already logged in
  #   sudo install -m600 /dev/stdin /var/lib/sancta-tick/oauth-token  # paste, Ctrl-D
  #   sudo nixos-rebuild switch --flake .#rpi5-full (only after the Pi cache gate: `docs/rpi5-switch-cache-check.md`)
  # See modules/services/sancta-heartbeat-tick.nix for the architecture.
  # CUTOVER 2026-07-22: Sancta migrated to sancta-choir (its soul + worker +
  # membrane now live on choir's encrypted volume). rpi5's autopilot was still
  # ticking a now-dead fork of the soul, so the heartbeat tick + gallery are
  # retired here. Home-system work continues on rpi5 (issue #537), but the
  # Sancta AGENT does not run here anymore.
  services.sancta-heartbeat-tick.enable = false;
  services.sancta-heartbeat-tick.oauthTokenFile = "/var/lib/sancta-tick/oauth-token";

  # Galeria — Painter's static viewer with the publish gate structurally on.
  # See modules/services/sancta-gallery.nix (council-20260711T174857Z-569898).
  # Retired in the 2026-07-22 cutover (see above) — Sancta lives on choir now.
  services.sancta-gallery.enable = false;

  # Fleet shared-memory commons — localhost-bound first deploy.
  # Cross-host access over Tailscale is a deliberate follow-up (bind the
  # tailscale IP / add a tailscale-serve unit) once the allow-all auth seam
  # is reviewed. Today: same-host writers (drop-box + local curl) only.
  services.sharedMemory.enable = true;

  # OpenAI Codex CLI for the full, active Pi profile. Keep this out of the
  # minimal rpi5 SD-image profile so bootstrap images stay small.
  customModules.codex.enable = true;

  # Answers the Kindle's Wi-Fi check for the isolated «kindle» VLAN (192.168.30.0/24).
  # UniFi routes that subnet to the Pi's LAN address. The Pi has no VLAN address.
  customModules.kindleStub = {
    enable = true;
    bindAddress = "192.168.1.37";
  };

  # Package overrides for memory-constrained ARM builds
  nixpkgs.overlays = [
    (final: prev: {
      # Override n8n to increase Node.js heap size during TypeScript compilation
      #
      # Problem: n8n 1.123+ build OOMs on ARM with default Node.js heap
      # Root cause: Node.js calculates heap based on available RAM at build time.
      #             On RPi5 with active services, only ~2-3GB RAM available → ~1.5-2GB default heap
      #             ARM TypeScript compilation requires ~6GB (more than x86_64 due to architecture)
      #
      # System resources: RPi5 4GB RAM + 8GB swapfile + ~2GB zram (dynamic)
      # Solution: Set 6GB heap limit to utilize swap effectively during build
      #
      # Note: This is a build-time requirement only. Runtime n8n uses default heap.
      #
      # TODO: Monitor n8n upstream - may be optimized in future releases
      n8n = prev.n8n.overrideAttrs (old: {
        NODE_OPTIONS = "--max-old-space-size=6144"; # 6GB heap for build-time TypeScript compilation
      });
    })
  ];

  # User scopes keep remote backends alive when a Tailscale SSH session ends.
  users.users.nixos.linger = true;

  # Locally-packaged tools available on this host. Ralphex orchestrates
  # Claude Code agents through multi-step plan files; lives in pkgs/ralphex.nix.

  environment.systemPackages = [
    # From the Pi's own package set (self.packages.* uses the root nixpkgs).
    # zmx and the remote shell's bash come from unstable, as zmx always did:
    # the vendor readline (8.3p1) lacks the fix for a crash when reverse
    # history search is interrupted, and unstable's glibc is already in the
    # closure through zmx.
    (pkgs.callPackage ../../pkgs/agterm-zmx-host.nix { zmx = pkgs.unstable.zmx; bash = pkgs.unstable.bash; })
    (pkgs.callPackage ../../pkgs/ralphex.nix { })
    # hass-cli — CLI agent-control level for Home Assistant
    pkgs.home-assistant-cli
    # websocat — first-class WebSocket client for HA WS-API diagnostics
    # (so checks don't depend on an off-PATH store python + hand-rolled framing)
    pkgs.websocat
  ];

  # Enable at cutover with the ciphertext and its recipient in secrets/secrets.nix.
  services.host-github-credential = {
    enable = false;
    user = "nixos";
    secretName = "rpi5-github-pat";
    file = "${self}/secrets/rpi5-github-pat.age";
  };

  # Agenix secrets for additional services
  age.secrets =
    let
      inherit (import ../../lib/secrets.nix { inherit self; }) secret ownedSecret;
    in
    {
      # Open-WebUI (disabled)
      # open-webui-secret-key = secret "open-webui-secret-key";
      openrouter-api-key = secret "openrouter-api-key"; # also used by n8n
      # tavily-api-key = secret "tavily-api-key";
      openai-api-key = secret "openai-api-key"; # also used by n8n
      # e2e-test-api-key = secret "e2e-test-api-key";

      # n8n workflow automation
      n8n-encryption-key = secret "n8n-encryption-key";
      n8n-admin-password = secret "n8n-admin-password";
      telegram-bot-token = secret "telegram-bot-token";

      # n8n API key for Claude Code MCP (workflow management)
      # Generate in n8n: Settings > API > Create API Key
      n8n-api-key = {
        file = "${self}/secrets/n8n-api-key.age";
        mode = "0400"; # Readable only by root (systemd service runs as root)
      };

      # CalDAV credentials for NixFrame calendar sidebar
      caldav-credentials = ownedSecret "nixframe" "caldav-credentials";

      # Home Assistant Long-Lived Access Token (LLAT) for agent-control tooling
      # (hass-cli + voska/hass-mcp). Minted in the HA UI after owner onboarding;
      # consumed by the home-assistant-mcp-claude oneshot and by hass-cli at use
      # time. Root-owned (default) — systemd HA and the MCP config oneshot both
      # run as root.
      home-assistant-token = secret "home-assistant-token";
      ha-vigil-token = ownedSecret "vigil" "ha-vigil-token";
      vigil-rpi5-contract-1 = {
        file = "${self}/secrets/vigil-rpi5-contract-1.age";
        owner = "vigil";
        group = "vigil";
        path = "/run/vigil-contracts/contract-1.toml";
        symlink = false;
      };
      vigil-rpi5-contract-2 = {
        file = "${self}/secrets/vigil-rpi5-contract-2.age";
        owner = "vigil";
        group = "vigil";
        path = "/run/vigil-contracts/contract-2.toml";
        symlink = false;
      };

      # Backup pull secrets
      rpi5-backup-ssh-key = {
        file = "${self}/secrets/rpi5-backup-ssh-key.age";
        mode = "0400";
      };
      restic-password = {
        file = "${self}/secrets/restic-password.age";
        mode = "0400";
      };
      backup-telegram-env = {
        file = "${self}/secrets/backup-telegram-env.age";
        # systemd reads EnvironmentFile as root before starting Vigil.
        mode = "0400";
      };

      # Durable weekly self-backup PUSH key (rpi5 → root@sancta-claw:/root/dr).
      # Owned by the backup user so the (non-root) sancta-self-backup service
      # can read it. Ships a PLACEHOLDER until Alexandru provisions the real
      # key; the service self-suppresses (no-auth) until then.
      sancta-selfbackup-push-ssh-key = {
        file = "${self}/secrets/sancta-selfbackup-push-ssh-key.age";
        mode = "0400";
        owner = "nixos";
      };

      # SSH private key for the soul-mirror PULL (rpi5 → choir:2222). rpi5 dials
      # choir and pulls the choir-local encrypted vault via read-only rrsync.
      # Recipient rule (secrets/secrets.nix) names rpi5, so only this host
      # decrypts it. The puller self-suppresses until the .age exists.
      soul-mirror-pull-ssh-key = secret "soul-mirror-pull-ssh-key";
    };

  services.vigil-units-stamp.enable = true;

  services.vigil = {
    enable = true;
    contractsDirs = [ ./vigil-contracts "/run/vigil-contracts" ];
    # disk-root.toml and units-failed.toml (stamp from vigil-units-stamp.nix).
    expectedContracts = 14;
    expectedRuntimeContracts = 2;
    telegramEnvFile = secret "backup-telegram-env";
    hassTokenFile = secret "ha-vigil-token";
    hassUrl = "http://127.0.0.1:8123";
    listenAddress = "100.106.93.87";
    cmdAllow = [ ];
  };

  # Advertise rpi5 as a Tailscale exit node for the tailnet.
  # Scoped here (not in modules/services/tailscale.nix) because that module is
  # shared with sancta-choir, sancta-claw, and zero-kuzea — none of which
  # should advertise exit-node. useRoutingFeatures = "both" enables IPv4/IPv6
  # forwarding via the NixOS module (sets net.ipv4.ip_forward etc).
  services.tailscale = {
    useRoutingFeatures = lib.mkForce "both";
    extraUpFlags = [ "--advertise-exit-node" ];
  };
  # `tailscale up` timed out at the 2026-10-27 01:20 boot and the unit stayed
  # failed; retry instead of waiting for a human.
  systemd.services.tailscaled-autoconnect.serviceConfig = {
    Restart = "on-failure";
    RestartSec = "30s";
  };

  # Open-WebUI DISABLED — too heavy for RPi5 (triton-llvm, torch, etc.)
  # To re-enable: uncomment imports above, secrets, and this block
  # services.open-webui-tailscale = { ... };

  # n8n Workflow Automation
  # Access via Tailscale HTTPS: https://rpi5.tail4249a9.ts.net:5678
  services.n8n-tailscale = {
    enable = true;
    encryptionKeyFile = secret "n8n-encryption-key";

    # OpenRouter API key - injected as OPENROUTER_API_KEY environment variable
    # Workflows can reference it using: Bearer {{ $env.OPENROUTER_API_KEY }}
    openrouterApiKeyFile = secret "openrouter-api-key";

    # OpenAI API key - for TTS pronunciation audio in image-to-anki workflow
    # Workflows can reference it using: Bearer {{ $env.OPENAI_API_KEY }}
    openaiApiKeyFile = openaiApiKeyPath;

    # Telegram bot token - for tender monitor and other workflow notifications
    telegramBotTokenFile = secret "telegram-bot-token";

    # N8N_BLOCK_ENV_ACCESS_IN_NODE is all-or-nothing: it blocks $env in ALL
    # expression fields (HTTP Request headers, etc.), not just Code nodes.
    # Our workflows use {{ $env.OPENROUTER_API_KEY }} in HTTP Request headers,
    # so we must keep this disabled until workflows migrate to n8n Credentials. (#229)
    blockEnvAccessInCode = false;

    # Lower concurrency for RPi5 resource constraints
    concurrencyLimit = 2;

    # Declarative workflows - imported on service start
    # Workflows must have stable "id" field for idempotency
    workflowsDir = "${self}/n8n-workflows";

    # Wait for this webhook to be registered before completing workflow sync
    # Prevents 404 errors when accessing webhooks immediately after n8n start
    webhookHealthCheck = "image-to-anki-ui";

    # Admin password for REST API authentication (required for community packages)
    adminPasswordFile = secret "n8n-admin-password";

    # Community packages installed via REST API
    # Requires adminPasswordFile to authenticate with n8n
    communityPackages = [ "n8n-nodes-zip" ];

    # Node.js built-in modules in Code nodes:
    # - crypto: efficient SHA256 hashing (pure JS is slow on ARM)
    # - fs, path: file-based job status tracking for async workflow patterns
    # - child_process: NixFrame HEIC→JPEG conversion (removing from Code nodes doesn't
    #   help — n8n's Execute Command node allows the same; n8n user is systemd-sandboxed)
    allowBuiltinModules = [
      "fs"
      "path"
      "crypto"
      "child_process"
    ];

    extraEnvironment = {
      # Enable n8n Public API for Claude Code MCP integration
      N8N_PUBLIC_API_DISABLED = "false";
      # Increase task runner heap for APKG assembly (reads all card files into one JSON blob)
      N8N_RUNNERS_MAX_OLD_SPACE_SIZE = "1024";
    };

    tailscaleServe.enable = true;
  };

  # n8n MCP Server for Claude Code - FULL MODE with workflow management
  # Enables Claude Code to create/update/delete workflows via n8n API
  services.n8n-mcp-claude = {
    n8nUrl = "http://127.0.0.1:5678";
    apiKeyFile = secret "n8n-api-key";
  };

  # Qdrant and Open-WebUI DISABLED — see comment above
  # services.qdrant-tailscale = { ... };
  # systemd.services.qdrant.serviceConfig = { ... };
  # systemd.services.open-webui.serviceConfig = { ... };

  # Gatus - Declarative status monitoring with HTTPS
  # Access via Tailscale HTTPS: https://rpi5.tail4249a9.ts.net:3001
  services.gatus-tailscale = {
    enable = true;
    port = 3001;

    ui = {
      title = "RPi5 Status";
      header = "Service Health Dashboard";
    };

    storage = {
      type = "sqlite";
      caching = true;
    };

    # HTTPS access via Tailscale Serve
    tailscaleServe = {
      enable = true;
      httpsPort = 3001;
    };

    # Home Assistant LLAT injected into Gatus's env as GATUS_API_KEY (written to
    # /run/gatus/env, kept out of the nix store), referenced as ${GATUS_API_KEY}
    # in the Home Assistant endpoint header below for an authenticated health check.
    apiKeyFile = config.age.secrets.home-assistant-token.path;

    # Keep aggregate history and add individual public-contract diagnostics.
    endpoints = (vigilDashboard {
      group = "rpi5";
      address = config.services.vigil.listenAddress;
      port = config.services.vigil.tickPort;
      directory = ./vigil-contracts;
    }) // (vigilDashboard {
      group = "choir";
      address = "100.94.191.54";
      directory = ../sancta-choir/vigil-contracts;
    }) // lib.optionalAttrs choirStudioN8n (vigilDashboard {
      # sq085: choir's vigil watches this contract only while the studio
      # n8n exists there, so the dashboard reads it under the SAME flag —
      # choir's own option, not a copy of it. Gate off = map unchanged.
      group = "choir";
      address = "100.94.191.54";
      directory = ../sancta-choir/vigil-contracts-n8n;
    }) // {
      rpi5-vigil = (httpEndpoint "rpi5" "Vigil" "http://${config.services.vigil.listenAddress}:${toString config.services.vigil.tickPort}/status") // {
        conditions = [ "[STATUS] == 200" "[BODY].stare == verde" ];
      };
      choir-vigil = (httpEndpoint "choir" "Vigil" "http://100.94.191.54:8747/status") // {
        conditions = [ "[STATUS] == 200" "[BODY].stare == verde" ];
      };
      # rpi5 local services (this host)
      # rpi5-open-webui = httpEndpoint "rpi5" "Open-WebUI" "http://127.0.0.1:8080/health";
      rpi5-n8n = nativeHttpEndpoint "rpi5" "n8n" "http://127.0.0.1:5678/healthz" [ "[BODY].status == ok" ];
      rpi5-n8n-readiness = nativeHttpEndpoint "rpi5" "n8n readiness" "http://127.0.0.1:5678/healthz/readiness" [ "[BODY].status == ok" ];
      # UI availability only: these GETs do not execute an upload or generation.
      rpi5-anki-workflow = nativeHttpEndpoint "rpi5" "Anki Workflow" "http://127.0.0.1:5678/webhook/image-to-anki-ui" [
        "[BODY] == pat(*<title>Image to Anki Deck</title>*)"
        ''[BODY] == pat(*<input type="file" id="fileInput"*)''
      ];
      rpi5-nixframe = nativeHttpEndpoint "rpi5" "NixFrame Upload" "http://127.0.0.1:5678/webhook/nixframe-ui" [
        "[BODY] == pat(*<title>Poze pentru ramă</title>*)"
        ''[BODY] == pat(*<input type="file" id="fileInput"*)''
      ];
      # Authenticated HA health check — Bearer token is the LLAT, expanded by
      # Gatus from GATUS_API_KEY at runtime (never rendered into the nix store).
      rpi5-home-assistant = (nativeHttpEndpoint "rpi5" "Home Assistant" "http://127.0.0.1:8123/api/" [ "[BODY].message == API running." ]) // {
        headers = { Authorization = "Bearer \${GATUS_API_KEY}"; };
      };
      rpi5-home-assistant-https = nativeHttpEndpoint "rpi5" "Home Assistant HTTPS" "https://rpi5.tail4249a9.ts.net:8123/manifest.json" [
        "[BODY].name == Home Assistant"
      ];
      # rpi5-qdrant = httpEndpoint "rpi5" "Qdrant" "http://127.0.0.1:6333/readyz";
      rpi5-tailscale = icmpEndpoint "rpi5" "Tailscale" "icmp://rpi5.tail4249a9.ts.net";

      # External services
      external-openrouter = {
        name = "OpenRouter API";
        group = "external";
        url = "https://openrouter.ai/api/v1/models";
        interval = "5m";
        conditions = [
          "[STATUS] == 200"
          "[RESPONSE_TIME] < 3000"
          "len([BODY].data) > 0"
          "has([BODY].data[0].id) == true"
        ];
        ui.dont-resolve-failed-conditions = true;
      };
    };

    # Read-only pilot: page + publication metadata, never private artifact URLs.
    # The owner requires at least one published image. This does not test rendering.
    suites.gallery-publication = {
      name = "Gallery publication";
      group = "choir";
      interval = "5m";
      timeout = "30s";
      endpoints = [
        {
          name = "Gallery page";
          url = "http://100.94.191.54:8739/";
          client.timeout = "10s";
          ui.dont-resolve-failed-conditions = true;
          conditions = [
            "[STATUS] == 200"
            "[BODY] == pat(*<img*)"
            "[BODY] == pat(*/api/latest*)"
          ];
        }
        {
          name = "Published image metadata";
          url = "http://100.94.191.54:8739/api/latest";
          client.timeout = "10s";
          ui.dont-resolve-failed-conditions = true;
          conditions = [
            "[STATUS] == 200"
            "[BODY].gate == true"
            "has([BODY].file) == true"
            "[BODY].file != null"
            "len([BODY].file) > 0"
            "has([BODY].mtime) == true"
            "[BODY].mtime != null"
            "has([BODY].server_ts) == true"
          ];
        }
      ];
    };
    # Paid/state-changing Open-WebUI and upload suites remain disabled.
  };

  # Gatus resource limits for RPi5
  systemd.services.gatus.serviceConfig = {
    MemoryMax = "256M";
    MemoryHigh = "192M";
    CPUQuota = "50%"; # Half a core max
    Nice = 15; # Lower priority than other services
  };

  # ──────────────────────────────────────────────────────────────
  # NixFrame — Digital photo frame (auto-detects HDMI output)
  # ──────────────────────────────────────────────────────────────
  # Displays rotating slideshow with clock sidebar on the TV.
  # Upload photos: https://rpi5.tail4249a9.ts.net:5678/webhook/nixframe-ui
  services.nixframe = {
    enable = true;
    weather.enable = true;
    calendar = {
      enable = true;
      credentialsFile = secret "caldav-credentials";
    };
  };

  # ──────────────────────────────────────────────────────────────
  # Home Assistant — declarative install via native services.home-assistant
  # ──────────────────────────────────────────────────────────────
  # Bound to 127.0.0.1:8123, fronted by Tailscale Serve HTTPS.
  # Access: https://rpi5.tail4249a9.ts.net:8123
  #
  # Phase A (autonomous): secretsFile is unset (null); HA serves the
  # onboarding page without an LLAT. All token wiring is deferred until
  # after the human completes onboarding and provisions the secret file —
  # see plan-home-assistant.md Tasks 5/6.
  services.home-assistant-tailscale = {
    enable = true;
    timeZone = "Europe/Bucharest";
    tailscaleServe.enable = true;
    # Roborock Saros 10 vacuum — bundles python-roborock so the cloud-light
    # integration (Roborock account login once, then local LAN control) can be
    # configured via the Add Integration UI / config flow.
    extraComponents = [ "roborock" ];
  };

  # DNS fallback. Tailscale takes /etc/resolv.conf over exclusively, and the file
  # persists across reboots, so until tailscaled is up after a boot the only
  # nameserver (100.100.100.100) answers nothing: on 2026-10-27 lookups failed
  # for the first half-minute. The gateway is appended as a second nameserver;
  # resolvers fall over to it when the first one is silent.
  networking.resolvconf.extraConfig = ''
    name_servers_append='192.168.1.1'
  '';

  # timesyncd NTP storm. Without systemd-networkd, /run/systemd/netif is absent,
  # so timesyncd's network monitor watches /run/systemd/ itself for its creation.
  # Every sandboxed unit start (PrivateTmp etc.) makes a /run/systemd/namespace-*
  # directory there; timesyncd took each one as a network change and re-polled:
  # with Vigil's per-minute tick probes that was ~10 NTP packets/min (strace,
  # 2026-11-21). An empty netif/links dir moves the watch off /run/systemd/.
  # Runtime test: 10 packets/min -> 0 in 2 min, NTPSynchronized=yes.
  systemd.tmpfiles.rules = [ "d /run/systemd/netif/links 0755 root root -" ];

  # python-roborock v4 login workaround. Roborock's v4 auth endpoint
  # (/api/v4/auth/email/login/code) returns "parameter error" (code 1002) for
  # some accounts/regions — confirmed for this account: every country/countryCode
  # /majorVersion variant fails, while the legacy v1 endpoints
  # (/api/v1/sendEmailCode + /api/v1/loginWithCode) succeed end-to-end. HA's
  # roborock config flow hard-codes request_code_v4 / code_login_v4, so it can
  # never finish setup (and would also break later on token-reauth). The library
  # already delegates to its working v1 methods when country/country_code are
  # unset, so we force that fallback branch unconditionally.
  #
  # The patch file fixes a second upstream fault: a DNS or connection failure
  # left the library as a raw aiohttp error, which Home Assistant treats as a
  # crashed setup and never retries. One failed lookup at boot (2026-10-27) kept
  # the vacuum unavailable for 15 days. Raised as RoborockException instead, it
  # becomes ConfigEntryNotReady and Home Assistant retries on its own.
  #
  # The second override layer provides orjson through meteorjson, as HA
  # 2026.12.2 does; see ./meteorjson.nix.
  #
  # orjson 3.12 reworded one error message, and one HA test compares its exact
  # text. The replaced line is upstream's own test change (home-assistant/core
  # 5bc3a5bb0f7e711ad6e3d8b50a8c7f3702a0b0df); every test still runs.
  services.home-assistant.package = (pkgs.home-assistant.override {
    packageOverrides = lib.composeExtensions (import ./meteorjson.nix { inherit pkgs; }) (_self: super: {
      python-roborock = super.python-roborock.overridePythonAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ./python-roborock-network-errors.patch ];
        postPatch = (old.postPatch or "") + ''
          substituteInPlace roborock/web_api.py \
            --replace-fail \
              'if await self.country_code is None or await self.country is None:' \
              'if True:  # nixos: v4 endpoint 1002s for some regions; force v1 request_code' \
            --replace-fail \
              'if country_code is None or country is None:' \
              'if True:  # nixos: force v1 code_login (v4 broken)'
        '';
        # Skip the stale upstream MQTT-setup test. test_set_value asserts a hardcoded
        # received-message count (==2), but python-roborock 3.8.0's
        # connected_a01_mqtt_client fixture now emits 3 setup messages — the upstream
        # test is out of sync with upstream's own MQTT setup. It is NOT our v1 web_api
        # patch (a different subsystem) and NOT a runtime fault (vacuum.saros_10 + the
        # roborock entities work end-to-end). The other 238 tests still run.
        disabledTests = (old.disabledTests or [ ]) ++ [ "test_set_value" ];
      });
    });
  }).overrideAttrs (old: {
    postPatch = old.postPatch + ''
      [ "$(grep -cF '"unexpected character: line 1 column 1 (char 0)"' tests/helpers/test_storage.py)" = 1 ]
      substituteInPlace tests/helpers/test_storage.py --replace-fail \
        '"unexpected character: line 1 column 1 (char 0)"' \
        '"unexpected character, expected a JSON value: line 1 column 1 (char 0)"'
    '';
  });

  # Explicit external/internal URLs so HA doesn't auto-detect behind the
  # Tailscale Serve reverse proxy — auto-detection sees http://127.0.0.1:8123
  # which breaks mobile app OAuth redirects (intermittent 400 on /auth/authorize).
  services.home-assistant.config.homeassistant = {
    external_url = "https://rpi5.tail4249a9.ts.net:8123";
    internal_url = "http://127.0.0.1:8123";
  };

  # Bluetooth: the RPi5 has an integrated BT adapter (hci0, UART serial0). Enable
  # the BlueZ stack so Home Assistant's bluetooth integration (pulled in by
  # default_config) can manage the adapter over D-Bus and move from setup_retry
  # to loaded. Without this, bluetoothd never runs and HA's BLE scanner fails.
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };

  # Local Samsung TV control via the core `samsungtv` integration (no cloud / no
  # SmartThings). HA (192.168.1.37/24) shares the LAN with the TVs — The Frame 75
  # (QE75LS03AAUXUA) at 192.168.1.50, verified directly reachable (8001/8002 open,
  # TokenAuthSupport, no AP isolation). HA pairs over wss :8002 (an "Allow" popup
  # on the TV) and powers it on via Wake-on-LAN — the `wake_on_lan` component
  # (loaded via config.wake_on_lan below) provides the send_magic_packet service
  # used by the turn-on automation (samsungtv's implicit WoL is deprecated).
  #
  # A component toggle here is a CACHE HIT, NOT a rebuild: on nixpkgs 25.11
  # extraComponents only feeds the systemd PYTHONPATH (and, for a serial component
  # such as zha, the unit's DeviceAllow and dialout group); the home-assistant drv is
  # unchanged and the deps (samsungtvws/wakeonlan/getmac/async-upnp-client) are
  # pure-python, already in the store. (A real HA rebuild — version bump or a
  # propagatedBuildInputs overlay — is the only OOM hazard, not this.) Note:
  # extraComponents REPLACES the module default, so the 4 base components are
  # restated alongside samsungtv + wake_on_lan.
  #
  # SmartThings was removed: the Samsung soundbar (S801B) + washer are cloud-only
  # and HA's smartthings integration needs the restricted `sse` OAuth scope, which
  # Samsung grants only to HA Cloud's account-linking app — not obtainable by a
  # self-hosted OAuth app, so unusable without Nabu Casa (home-assistant/core#139551).
  #
  # Local IoT appliance integrations. `tplink` (python-kasa) controls the Tapo
  # P110 smart plug + energy sensors over the local KLAP protocol (cache-hit,
  # pure-python).
  # Daily check of the running Home Assistant against its published security alerts.
  services.advisory-check.enable = true;

  services.home-assistant.extraComponents = [
    "default_config"
    "met"
    "esphome"
    "rpi_power"
    "samsungtv"
    "wake_on_lan"
    "tplink"
    # Google Cast — local media control of the Samsung S801B soundbar, which has
    # Chromecast built-in (ports 8008/8009; DLNA is NOT available on this B-series
    # soundbar). Gives a media_player for play/pause/volume/cast-audio/TTS over the
    # LAN (hardware power/source/EQ still require SmartThings). Auto-discovers via
    # zeroconf (default_config) — no credentials needed.
    "cast"
    # Zigbee through a USB radio (SkyConnect). zha is a serial component, so the HA
    # module grants the unit tty DeviceAllow and the dialout group. sky_connect adds
    # the radio's hardware/firmware integration.
    "zha"
    "homeassistant_sky_connect"
  ];

  # Load the wake_on_lan integration (YAML-only, no config flow) so the
  # wake_on_lan.send_magic_packet service is registered for the Samsung TV
  # turn-on automation.
  services.home-assistant.config.wake_on_lan = { };

  # Wake-on-LAN turn-on automation for The Frame, declared in Nix because this
  # configuration.yaml does not `!include automations.yaml` (so UI/API-created
  # automations do not load). Fires the samsungtv `turn_on` trigger when HA is
  # asked to power the TV on while it is in standby, and sends a magic packet to
  # its MAC. Replaces samsungtv's deprecated implicit Wake-on-LAN.
  services.home-assistant.config.automation = [
    {
      id = "frame75_wol";
      alias = "The Frame 75 - Wake on LAN";
      mode = "single";
      trigger = [
        {
          platform = "samsungtv.turn_on";
          entity_id = "media_player.samsung_the_frame_75_qe75ls03aauxua";
        }
      ];
      action = [
        {
          service = "wake_on_lan.send_magic_packet";
          data.mac = "64:07:f6:da:ca:3d";
        }
      ];
    }
    # Zigbee button (LUMI lumi.sensor_switch, paired via ZHA) for the Coridor vacuum.
    # Bound to this button's IEEE and one explicit ZHA command per trigger; never
    # "release" or attribute_updated. Fixed actions only: no event data reaches a
    # service call. Short press starts the Coridor routine only when the vacuum is
    # docked and outside quiet hours; long press sends it home. mode single plus the
    # final 5 s delay drops repeat presses.
    {
      id = "zigbee_button_coridor";
      alias = "Zigbee button - Coridor vacuum";
      mode = "single";
      max_exceeded = "silent";
      trigger = [
        {
          platform = "event";
          id = "short";
          event_type = "zha_event";
          # A nested dict here makes HA match with a voluptuous schema (extra keys
          # allowed), so args.click_type must equal "single".
          event_data = {
            device_ieee = "00:15:8d:00:03:95:59:90";
            command = "click";
            args.click_type = "single";
          };
        }
        {
          platform = "event";
          id = "long";
          event_type = "zha_event";
          event_data = {
            device_ieee = "00:15:8d:00:03:95:59:90";
            command = "hold";
          };
        }
      ];
      action = [
        {
          choose = [
            {
              conditions = [
                {
                  condition = "trigger";
                  id = "short";
                }
                {
                  condition = "state";
                  entity_id = "vacuum.saros_10";
                  state = "docked";
                }
                {
                  condition = "time";
                  after = "08:00:00";
                  before = "22:00:00";
                }
              ];
              sequence = [
                {
                  service = "button.press";
                  target.entity_id = "button.saros_10_coridor_vacuum";
                }
              ];
            }
            {
              conditions = [
                {
                  condition = "trigger";
                  id = "long";
                }
                {
                  condition = "state";
                  entity_id = "vacuum.saros_10";
                  state = [
                    "cleaning"
                    "paused"
                    "returning"
                  ];
                }
              ];
              sequence = [
                {
                  service = "vacuum.return_to_base";
                  target.entity_id = "vacuum.saros_10";
                }
              ];
            }
          ];
        }
        { delay.seconds = 5; }
      ];
    }
  ];

  # ── Aspirator: ordered multi-room cleaning queue ───────────────────────
  # Backs the "Aspirator" storage dashboard's per-room selection (native-app
  # behaviour: tap appends a room, tap again removes and the rest re-number,
  # Start cleans the queue in order). A text helper holds a CSV of Roborock
  # segment ids in tap order; the room buttons toggle membership through
  # script.vacuum_room_toggle. Declared in Nix (not the UI) because this
  # configuration.yaml has no `script:` / `input_text:` !include, so
  # storage/UI-created scripts never load here. Segment ids are authoritative
  # from the vacuum's get_room_mapping (1 Hol · 2 Dormitor · 3 Dormitor 1 ·
  # 4 Baie · 5 Dormitor 2 · 6 Living · 7 Bucătărie).
  services.home-assistant.config.input_text.vacuum_queue = {
    name = "Vacuum queue";
    min = 0;
    max = 255;
    initial = "";
    icon = "mdi:playlist-play";
  };

  services.home-assistant.config.script = {
    # Toggle one segment in the ordered CSV queue. The whole computation is a
    # single self-contained template on set_value (no cross-variable refs) —
    # Nix serialises attrset keys alphabetically, so a multi-key `variables`
    # block whose entries reference each other would render out of order.
    # Guarded to the 7 real segment ids: it is a globally-callable HA service,
    # so an out-of-range/non-numeric `segment` must not poison the queue
    # (Jinja `int` defaults to 0, which would later send segment 0 to
    # app_segment_clean) — invalid input is a silent no-op.
    vacuum_room_toggle = {
      alias = "Vacuum room toggle";
      mode = "queued";
      max = 20;
      fields.segment = {
        description = "Roborock segment id to toggle in the queue (1-7)";
        example = "1";
      };
      sequence = [
        {
          choose = [
            {
              conditions = [
                {
                  condition = "template";
                  value_template = "{{ (segment | int(0)) in [1, 2, 3, 4, 5, 6, 7] }}";
                }
              ];
              sequence = [
                {
                  service = "input_text.set_value";
                  target.entity_id = "input_text.vacuum_queue";
                  data.value = "{% set q = states('input_text.vacuum_queue').split(',') | select('!=', '') | list %}{% set seg = segment | string %}{% if seg in q %}{{ q | reject('eq', seg) | join(',') }}{% else %}{{ (q + [seg]) | join(',') }}{% endif %}";
                }
              ];
            }
          ];
        }
      ];
    };

    # Clean the queued segments in order, then clear the queue. No-op when
    # the queue is empty (never dispatches an empty app_segment_clean). The
    # queue is read inline in both the guard and params — no shared variable.
    vacuum_start_queue = {
      alias = "Vacuum start queue";
      mode = "single";
      sequence = [
        {
          choose = [
            {
              conditions = [
                {
                  condition = "template";
                  value_template = "{{ (states('input_text.vacuum_queue').split(',') | select('!=', '') | list) | length > 0 }}";
                }
              ];
              sequence = [
                {
                  service = "vacuum.send_command";
                  target.entity_id = "vacuum.saros_10";
                  data = {
                    command = "app_segment_clean";
                    params = "{{ states('input_text.vacuum_queue').split(',') | select('!=', '') | map('int') | list }}";
                  };
                }
                {
                  service = "input_text.set_value";
                  target.entity_id = "input_text.vacuum_queue";
                  data.value = "";
                }
              ];
            }
          ];
        }
      ];
    };

    vacuum_clear_queue = {
      alias = "Vacuum clear queue";
      mode = "single";
      sequence = [
        {
          service = "input_text.set_value";
          target.entity_id = "input_text.vacuum_queue";
          data.value = "";
        }
      ];
    };
  };

  # HA MCP server for Claude Code. Phase B (post-onboarding): tokenFile points
  # at the agenix-decrypted LLAT, so the per-user oneshot injects HA_TOKEN into
  # the MCP entry. The runtime `if [ -f tokenFile ]` guard in the oneshot reads
  # the decrypted file at /run/agenix/home-assistant-token.
  services.home-assistant-mcp-claude = {
    enable = true;
    users = [ "nixos" ];
    haUrl = "http://127.0.0.1:8123";
    tokenFile = config.age.secrets.home-assistant-token.path;
  };

  # ── Backup: pull from sancta-claw ──────────────────────────────────────
  # Daily rsync → tmpfs staging → restic encrypted repo
  # See modules/services/backup-pull.nix for architecture details
  #
  # DISABLED 2026-07-22, now PERMANENT: sancta-claw was destroyed and
  # retired for good (see docs/retired.md, 2026-08-20) — it is not coming
  # back, so this is no longer "disposition undecided." This is NOT a
  # one-line flip back to enable = true: remoteHost/sshKeyFile below still
  # point at the dead sancta-claw box, so re-enabling backup-pull means
  # re-pointing it at a new backup source, not just flipping the flag.
  services.backup-pull = {
    enable = false;
    remoteHost = "46.225.168.24"; # sancta-claw public IP (bypasses Tailscale SSH policy) — RETIRED, box no longer exists
    remotePaths = [ "/" ]; # relative to rrsync root (/var/lib/openclaw)
    sshKeyFile = secret "rpi5-backup-ssh-key";
    resticPasswordFile = secret "restic-password";
    excludePatterns = [
      "sessions/"
      "*.log"
      ".cache/"
      "node_modules/"
      ".npm/"
      ".npm-global/lib/"
      "models/" # whisper models (~607M), re-downloadable
      ".config/vdirsyncer/" # contains plaintext CalDAV credentials (in agenix)
      ".node-compile-cache/" # transient Node.js bytecode cache
    ];
    telegramEnvFile = secret "backup-telegram-env";
  };

  # ── Durable weekly Sancta SELF-backup ──────────────────────────────────
  # Replaces the fragile session-cron: a hardened systemd timer + service that
  # tar+gzip+dual-recipient-age-encrypts the self (index + memory + CLAUDE.md),
  # pushes it OFF-DEVICE to root@sancta-claw:/root/dr, VERIFIES the remote
  # sha256 end-to-end, prunes to the last 4, and fails LOUD (feed alert via
  # OnFailure) rather than silently. Dual-recipient (age recovery key +
  # Alexandru's ssh pubkey) is LOAD-BEARING — a 2026-07-07 restore test proved
  # a recovery-only archive was unrestorable with the ssh key he holds.
  # See modules/services/sancta-self-backup.nix.
  # CUTOVER 2026-07-22: disabled here — this backed up rpi5's soul (now a dead
  # fork) and pushed to sancta-claw (powered down). The self-backup will be
  # re-established ON sancta-choir (protecting the live soul, pushing off-device
  # to rpi5) as a follow-up, once the choir→rpi5 push key is provisioned.
  services.sancta-self-backup = {
    enable = false;
    sshKeyFile = secret "sancta-selfbackup-push-ssh-key";
  };

  # Soul-mirror PULL: rpi5 dials choir's OpenSSH listener over the tailnet and
  # pulls the local encrypted soul vault via read-only rrsync. Zero-knowledge
  # (only ciphertext lands here). Self-suppresses until the pull key .age exists.
  services.soul-mirror-pull = {
    enable = true;
    sshKeyFile = config.age.secrets.soul-mirror-pull-ssh-key.path;
    remoteHost = "100.94.191.54";
    remotePort = 2222;
    # Choir's existing OpenSSH host key, also recorded as its public age recipient.
    knownHostsEntry = "[100.94.191.54]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMhS/MNrRr4FLmfWv2jNWz7WTr/AnD9fD3keXltRWXe";
  };

  # Operator alert when the DNS-watchdog crash-loop breaker opens (#450).
  # Reuses the backup alert credentials (TELEGRAM_BOT_TOKEN + TELEGRAM_CHAT_ID).
  services.tailscale-dns-watchdog.telegramEnvFile = secret "backup-telegram-env";

  # Add n8n to nixframe group so it can write photos to nixframe's home dir
  users.users.n8n.extraGroups = [ "nixframe" ];

  # Add ImageMagick to n8n PATH for HEIC conversion and EXIF auto-orient
  # Allow n8n to write to nixframe photo directory (ProtectSystem=strict blocks it)
  systemd.services.n8n = {
    path = [ pkgs.imagemagick ];
    serviceConfig = {
      ReadWritePaths = [ "/var/lib/nixframe/photos" ];
      MemoryMax = "1536M";
      MemoryHigh = "1280M";
      CPUQuota = "200%"; # 2 cores max
      Nice = 7; # Between Open-WebUI (5) and qdrant (10)
    };
  };

  # ── Security hardening (overrides base rpi5 bootstrap defaults) ─────────
  # Base rpi5 allows password auth + passwordless sudo for SD-card first boot.
  # In production (rpi5-full), lock these down via ssh-hardened.nix import.
  #
  # Passwordless sudo for nixos user is safe here because:
  # - SSH password auth is disabled (key-only)
  # - The nixos user is accessed via `su` from root (who is also key-only)
  # security.sudo.wheelNeedsPassword left at base default (false)

  # Fresh install — NixOS 25.05
  system.stateVersion = "25.05";
}
