{
  description = "NixOS configurations for multiple machines";

  inputs = {
    # Upgraded from nixos-25.05 to fix CVE-2025-68613 (n8n RCE, CVSS 9.9)
    # nixos-25.05 has n8n 1.91.3 (vulnerable); nixos-25.11 has n8n 1.123.23 (patched)
    # Choir tracks the root release. The Pi keeps the vendor's 25.11 base.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Codex CLI only (customModules.codex). Tracks the nixpkgs-unstable
    # branch, which gets new codex releases days before nixos-unstable, so
    # codex can move forward without dragging every other pkgs.unstable
    # consumer (and claude-code, which follows nixpkgs-unstable) with it.
    # Bump on its own: nix flake update nixpkgs-codex
    nixpkgs-codex.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager-pi = {
      url = "github:nix-community/home-manager/release-25.11";
      inputs.nixpkgs.follows = "nixos-raspberrypi/nixpkgs";
    };
    # First upstream revision that limits flake outputs to Linux (#101).
    vscode-server.url = "github:nix-community/nixos-vscode-server/2f984dfbe7e5271b5c413d3e734374cc1306c921";
    agenix = {
      # Unpinned from 0.15.0: that tag uses substituteAll, removed in nixpkgs 25.11.
      # Main branch uses replaceVars. Pin to next release when available.
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Raspberry Pi 5 support - provides kernel 6.12.34, firmware, and config.txt management
    # Uses nvmd/nixos-raspberrypi which has the same kernel as the pre-built SD image
    # Cache: nixos-raspberrypi.cachix.org
    # See: https://github.com/nvmd/nixos-raspberrypi
    #
    # INTENTIONALLY no `inputs.nixpkgs.follows = "nixpkgs"` (#182): the
    # nixos-raspberrypi binary cache (kernel, firmware) is built against ITS
    # pinned nixpkgs. Following our nixpkgs would change the kernel derivation
    # hash and force multi-hour from-source kernel builds on the 4GB Pi.
    # Both Pi configurations and their Home Manager input follow the
    # vendor's nixpkgs pin.
    nixos-raspberrypi = {
      url = "github:nvmd/nixos-raspberrypi";
    };
    # Claude Code - auto-updated hourly from npm
    # See: https://github.com/sadjow/claude-code-nix
    claude-code = {
      url = "github:sadjow/claude-code-nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    # User-level Claude Code config (skills, agents, slash commands, HM module).
    # Public repo, no auth needed.
    claude-shared = {
      url = "github:alexandru-savinov/claude-shared";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
      inputs.claude-code.follows = "claude-code";
    };
    # Open-WebUI OpenRouter cost tracking filter function.
    # Displays per-request cost (from OpenRouter's generation endpoint),
    # tokens, speed, and remaining credits in the message status area.
    owui-openrouter-stats = {
      url = "github:karamanliev/open-webui-openrouter-stats";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, nixpkgs-unstable, home-manager, vscode-server, agenix, nixos-raspberrypi, claude-code, claude-shared, owui-openrouter-stats, ... }@inputs:
    let
      # Systems that can run our scripts and packages
      supportedSystems = [ "x86_64-linux" "aarch64-linux" ];

      # Helper function to generate an attribute set for each system
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;

      # Import nixpkgs for each system
      # allowUnfree needed for open-webui (changed to "Open WebUI License" in 25.11)
      nixpkgsFor = forAllSystems (system: import nixpkgs { inherit system; config.allowUnfree = true; });

      # Import unstable nixpkgs for a system. The config is explicit rather
      # than the host's `prev.config`: it must stay exactly what the hosts
      # built with before pkgs.unstable existed, so the move to the overlay
      # changed no derivation (toplevel drvPaths identical across the move).
      importUnstable = system: import nixpkgs-unstable {
        inherit system;
        config.allowUnfree = true;
      };

      # One memoized import per architecture, `let`-bound here and shared by
      # reference (host `specialArgs`-equivalent overlay + the `packages`
      # output) — never called fresh per use site. Nix does not memoize
      # across separate function-call sites, so without this, each host's
      # overlay and the `packages` output would each force their own
      # from-scratch nixpkgs-unstable evaluation (up to 3x on aarch64 alone),
      # which is what drove evaluation memory to 98% pressure before.
      unstablePkgsFor = forAllSystems importUnstable;

      # Same memoized-per-architecture rule for the codex-only nixpkgs.
      # Only `.codex` is ever forced from it, and nixpkgs is lazy, so the
      # extra eval cost is that one package's closure, not a second full
      # package set. Codex is Apache-2.0, so no allowUnfree here.
      codexPkgsFor = forAllSystems (system: import inputs.nixpkgs-codex { inherit system; });

      # Exposes nixos-unstable as `pkgs.unstable` in every host, so modules
      # write `pkgs.unstable.foo` instead of taking a `pkgs-unstable`
      # specialArg (NixCon 2026, Yifei Sun: "modules without specialArgs").
      # An overlay and never `nixpkgs.pkgs`: setting `nixpkgs.pkgs` makes
      # NixOS ignore `nixpkgs.overlays`, which nixos-raspberrypi relies on.
      # Takes the pre-imported set (from `unstablePkgsFor` above) rather than
      # importing itself, so every host sharing an architecture shares the
      # same evaluation instead of paying for its own.
      mkUnstableOverlay = u: c: {
        nixpkgs.overlays = [
          (final: prev: {
            unstable = u;
            # nixpkgs-codex, read only by modules/services/codex.nix.
            codexPkgs = c;
          })
        ];
      };

      # Agenix CLI package module (shared across all hosts)
      # Built from the host's own package set, so the Pi gets the CLI from its
      # vendor nixpkgs (agenix.packages.* would use the root nixpkgs).
      agenixModule = { pkgs, ... }: {
        environment.systemPackages = [
          (pkgs.callPackage "${agenix}/pkgs/agenix.nix" { })
        ];
      };

      # hermesAgentPatched (the hermes-claw hash-patch overlay) was removed
      # 2026-08-20 with the host it existed solely to serve — see
      # docs/retired.md. Restore from git history if hermes-agent ever
      # returns to a live host.
    in
    {
      # Formatter for `nix fmt`
      #
      # A bare `nix fmt` passes NO file arguments to the formatter binary.
      # nixpkgs-fmt with no args formats stdin — and if stdin happens to be
      # an open socket/pipe (e.g. a shell harness that leaves stdin open for
      # commands containing a heredoc), it blocks forever waiting for EOF.
      # This wrapper makes that mechanically impossible: with no args it
      # explicitly formats the flake root instead of stdin — $PRJ_ROOT, which
      # `nix fmt` sets to the closest parent flake, so a bare run from a
      # subdirectory still covers the whole repo ("." only as fallback);
      # with args (e.g. CI's `nix fmt -- --check .`) it passes them
      # straight through unchanged.
      formatter = forAllSystems (system:
        nixpkgsFor.${system}.writeShellApplication {
          name = "nixpkgs-fmt-wrapper";
          runtimeInputs = [ nixpkgsFor.${system}.nixpkgs-fmt ];
          text = ''
            if [ "$#" -eq 0 ]; then
              exec nixpkgs-fmt "''${PRJ_ROOT:-.}"
            else
              exec nixpkgs-fmt "$@"
            fi
          '';
        });

      # Exportable NixOS modules for use in external flakes
      # Usage in external flake:
      #   inputs.nixos-config.url = "github:alexandru-savinov/nixos-config";
      #   modules = [ nixos-config.nixosModules.dev-tools ];
      nixosModules = {
        # Common base configuration (SSH, zram, flakes, /bin/bash shim)
        common = ./hosts/common.nix;

        # Claude Code package + user-level config via claude-shared flake.
        # Requires both `claude-code` and `claude-shared` flake inputs passed
        # via specialArgs. Enable with:
        #   customModules.claudeShared = { enable = true; users = [ "nixos" ]; };
        claudeShared = ./modules/services/claude-shared.nix;

        # Dynamic binary support (nix-ld for running non-Nix binaries)
        nix-ld = ./modules/system/nix-ld.nix;

        # Development tools package set (editors, dev tools, nix tooling)
        # Optional: provide `pkgs.unstable` for the latest github-copilot-cli
        # (without it the stable package is used). Example module:
        #   { nixpkgs.overlays = [ (final: prev: {
        #       unstable = import nixpkgs-unstable { inherit (prev.stdenv.hostPlatform) system; };
        #     }) ]; }
        # Enable with: customModules.dev-tools.enable = true;
        dev-tools = ./modules/system/dev-tools.nix;
      };

      # NixOS system configurations
      nixosConfigurations = {
        # x86_64 VPS server
        sancta-choir = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = {
            inherit self claude-code claude-shared owui-openrouter-stats;
          };
          modules = [
            ./hosts/sancta-choir/configuration.nix
            # Record the flake revision in the system closure
            # (`nixos-version --configuration-revision`, and the store GC's
            # generation log). A dirty tree records its dirtyRev.
            { system.configurationRevision = self.rev or self.dirtyRev or null; }
            home-manager.nixosModules.home-manager
            vscode-server.nixosModules.default
            agenix.nixosModules.default
            agenixModule
            (mkUnstableOverlay unstablePkgsFor.x86_64-linux codexPkgsFor.x86_64-linux)
          ];
        };

        # sancta-claw, hermes-claw, zero-kuzea: retired 2026-08-20 — the
        # machines are destroyed (no tailnet response, gone for good). See
        # docs/retired.md for the record and the restore command.

        # Raspberry Pi 5 (aarch64) - Minimal config for SD image builds
        # Uses nvmd/nixos-raspberrypi for kernel 6.12.34 (same as pre-built SD image)
        # Cache: nixos-raspberrypi.cachix.org
        # Build SD image with: nix build .#images.rpi5-sd-image
        rpi5 = nixos-raspberrypi.lib.nixosSystem {
          specialArgs = {
            inherit nixos-raspberrypi self claude-code claude-shared;
          };
          modules = [
            nixos-raspberrypi.nixosModules.raspberry-pi-5.base
            ./hosts/rpi5/configuration.nix
            inputs.home-manager-pi.nixosModules.home-manager
            vscode-server.nixosModules.default
            agenix.nixosModules.default
            agenixModule
            (mkUnstableOverlay unstablePkgsFor.aarch64-linux codexPkgsFor.aarch64-linux)
          ];
        };

        # Raspberry Pi 5 (aarch64) - Full config with all services
        # IMPORTANT: Only build this NATIVELY on the RPi5, not via QEMU emulation
        # chromadb/Open-WebUI fail under QEMU - use rpi5 config for SD image builds
        #
        # After first boot with minimal SD image, rebuild natively:
        #   sudo nixos-rebuild switch --flake .#rpi5-full (only after the Pi cache gate: `docs/rpi5-switch-cache-check.md`)
        rpi5-full = nixos-raspberrypi.lib.nixosSystem {
          specialArgs = {
            inherit nixos-raspberrypi self claude-code claude-shared;
          };
          modules = [
            nixos-raspberrypi.nixosModules.raspberry-pi-5.base
            ./hosts/rpi5-full/configuration.nix
            inputs.home-manager-pi.nixosModules.home-manager
            vscode-server.nixosModules.default
            agenix.nixosModules.default
            agenixModule
            (mkUnstableOverlay unstablePkgsFor.aarch64-linux codexPkgsFor.aarch64-linux)
          ];
        };
      };

      # SD Image for Raspberry Pi 5
      # Build with: nix build .#rpi5-sd-image
      images = {
        rpi5-sd-image = self.nixosConfigurations.rpi5.config.system.build.sdImage;
      };

      # Packages - scripts that can be built and run
      packages = forAllSystems (system:
        let
          pkgs = nixpkgsFor.${system};
          unstable = unstablePkgsFor.${system};
        in
        {
          # Default package (what runs with `nix run github:user/repo`)
          default = self.packages.${system}.install;

          # Ralphex — orchestrates Claude Code agents through plan files.
          # See pkgs/ralphex.nix; install via environment.systemPackages.
          ralphex = pkgs.callPackage ./pkgs/ralphex.nix { };

          vigil = pkgs.callPackage ./pkgs/vigil.nix { };

          # Declarative n8n VM test (#42). A package (not a check) so plain
          # `nix flake check` stays light — see the note in the checks
          # section. CI builds it in the "Build x86_64 Configs" job; run
          # locally with: nix build .#n8n-declarative-test
          n8n-declarative-test = import ./tests/n8n-declarative.nix { inherit pkgs self; };

          # Fresh system installation script
          install = pkgs.writeShellApplication {
            name = "nixos-install";
            runtimeInputs = with pkgs; [
              git
              nixos-rebuild
              coreutils
            ];
            text = builtins.readFile ./scripts/install.sh;
          };

          # Deployment script for updates
          deploy = pkgs.writeShellApplication {
            name = "nixos-deploy";
            runtimeInputs = with pkgs; [
              git
              nixos-rebuild
              coreutils
              gnugrep
              gnused
            ];
            text = builtins.readFile ./scripts/deploy.sh;
          };

          # Bootstrap script for remote infection
          bootstrap = pkgs.writeShellApplication {
            name = "nixos-bootstrap";
            runtimeInputs = with pkgs; [
              curl
              git
              coreutils
            ];
            text = builtins.readFile ./scripts/bootstrap.sh;
          };
          # Shared helper for choir (x86_64) and rpi5 (aarch64).
          agterm-zmx-host = pkgs.callPackage ./pkgs/agterm-zmx-host.nix {
            zmx = unstable.zmx;
          };
          # Explicit PTY acceptance; keep terminal timing out of general checks.
          agterm-zmx-tests = pkgs.callPackage ./pkgs/agterm-zmx-tests.nix {
            integration = true;
            zmx = unstable.zmx;
          };
        });

      # CI evaluates all systems and builds the x86_64 checks on x86_64 runners.
      # Module eval tests are architecture-independent (they test option merging).
      checks.x86_64-linux =
        let
          pkgs = nixpkgsFor.x86_64-linux;
        in
        {
          agterm-zmx = pkgs.callPackage ./pkgs/agterm-zmx-tests.nix { };
          agterm-sancta-scope = import ./tests/agterm-sancta-scope.nix {
            inherit pkgs self;
          };
          # Module evaluation tests — verify all service modules evaluate
          # correctly with minimal config, and that assertions fire for
          # invalid inputs (e.g. secrets in /nix/store).
          module-eval = import ./tests/module-eval.nix {
            inherit pkgs nixpkgs self;
          };

          # Installed-binary fixtures use actual evaluated assertions, loopback only.
          gatus-native = import ./tests/gatus-native.nix {
            inherit pkgs;
            settings = self.nixosConfigurations.rpi5-full.config.services.gatus.settings;
          };

          # Builds the Kindle reader: fails if a picture anchor in pictures.json no longer resolves.
          kindle-reader = import ./modules/services/kindle-stub/reader.nix { inherit pkgs; };

          gatus-gallery = import ./tests/gatus-gallery.nix {
            inherit pkgs;
            settings = self.nixosConfigurations.rpi5-full.config.services.gatus.settings;
          };

          vigil-public-contracts-rpi5 = import ./pkgs/vigil-public-contracts.nix {
            inherit pkgs;
            vigil = self.packages.x86_64-linux.vigil;
            directories = [ ./hosts/rpi5-full/vigil-contracts ];
          };

          vigil-public-contracts-choir = import ./pkgs/vigil-public-contracts.nix {
            inherit pkgs;
            vigil = self.packages.x86_64-linux.vigil;
            directories = [ ./hosts/sancta-choir/vigil-contracts ./hosts/sancta-choir/vigil-contracts-n8n ];
          };

          # Agenix recipient-drift + fail-open corruption guard (#448):
          # on-disk `-> ` stanza counts must match secrets.nix declarations,
          # and no .age payload may carry the empty-plaintext signature.
          secrets-recipient-guard = import ./tests/secrets-recipient-guard.nix { inherit pkgs; };

          # Workflow JSON sanity (#100): malformed JSON or a missing stable
          # `id` used to fail only at runtime during ExecStartPost import.
          n8n-workflows-valid = import ./tests/n8n-workflows-valid.nix { inherit pkgs; };

          # The review poster is the merge gate (#550): it turns findings into
          # threads that `required_conversation_resolution` blocks on. If it
          # silently stops posting, findings silently stop gating.
          claude-review-poster = import ./tests/claude-review-poster.nix { inherit pkgs; };

          # The other half of that gate (2026-08-22): the verdict step, which
          # fails the check itself instead of waiting for a human to resolve a
          # thread. It used to go red only on CRITICAL/HIGH, so a MEDIUM was
          # posted and `claude-review` still passed — PR #569 is the worked
          # example. These cases pin the LOW/not-LOW boundary and prove the
          # MEDIUM arm actually flips it, which a green check alone never shows.
          claude-review-verdict = import ./tests/claude-review-verdict.nix { inherit pkgs; };

          # choir-store-gc: booted and current generations survive GC.
          choir-store-gc = import ./tests/choir-store-gc.nix { inherit pkgs; };

          # Session-aware /tmp reaper: live/resumable kept, stale removed, symlinks not followed.
          choir-tmp-session-reaper = import ./tests/choir-tmp-session-reaper.nix { inherit pkgs; };

          sancta-soul-mirror-cleanup = import ./tests/sancta-soul-mirror-cleanup.nix { inherit pkgs; };
          soul-mirror-pull = import ./tests/soul-mirror-pull.nix { inherit pkgs; };

          # Commit-range secret scanner: catches a value added then removed in one range.
          gitleaks-commits = import ./tests/gitleaks-commits.nix { inherit pkgs; };

          # n8n secret reader: trims like EnvironmentFile, fails closed on no value.
          n8n-read-secret = import ./tests/n8n-read-secret.nix { inherit pkgs; };

          # n8n database tightening: a vanishing sidecar is not an error; an open file is.
          n8n-tighten-db = import ./tests/n8n-tighten-db.nix { inherit pkgs; };

          # deploy/install/bootstrap: argument checks run before any nix call.
          deploy-scripts-args = import ./tests/deploy-scripts-args.nix { inherit pkgs; };
          # Daily advisory check: version-range and component logic against fixture feeds.
          advisory-check = import ./tests/advisory-check.nix { inherit pkgs; };
          # The committed HA integration data matches a fresh run of its generator
          # on the Home Assistant source rpi5-full deploys.
          advisory-check-ha-components = import ./tests/advisory-check-ha-components.nix {
            inherit pkgs;
            rpiSrc = self.nixosConfigurations.rpi5-full.config.services.home-assistant.package.src;
          };

          # Read-only diag account dispatcher: fixed verbs, validated args, no eval.
          choir-diag = import ./tests/choir-diag.nix { inherit pkgs; };
          errorflow-alert-vm = import ./tests/errorflow-alert-vm.nix { inherit pkgs; };
          crowdsec-2611-vm = import ./tests/crowdsec-2611-vm.nix {
            inherit pkgs;
            legacyCrowdsec = nixos-raspberrypi.inputs.nixpkgs.legacyPackages.x86_64-linux.crowdsec;
          };
          sancta-inbox = import ./tests/sancta-inbox.nix { inherit pkgs; };

          # Stage-4 dead-man: restores Tailscale SSH, restarting tailscaled if it is down.
          choir-ssh-revert = import ./tests/choir-ssh-revert.nix { inherit pkgs; };

          # Pinned-file Tailscale Service: serves only matching bytes, clears only its own service.
          svc-game = import ./tests/svc-game.nix { inherit pkgs; };
          # Game releases without a system installation: the pin command with fake tools, then in a real system.
          svc-game-pin = import ./tests/svc-game-pin.nix { inherit pkgs; };
          svc-game-pin-vm = import ./tests/svc-game-pin-vm.nix { inherit pkgs; };

          rpi5-serve = import ./tests/rpi5-serve.nix { inherit pkgs; };

          # The report must come from successful schema-validated action output.
          claude-review-report = import ./tests/claude-review-report.nix { inherit pkgs; };

          # Heartbeat membrane-reflection guard (#519): runs the shared
          # trusted-context jq against fractional-second (…NNN Z) fixtures —
          # the real new Date().toISOString() form — and asserts the parsed
          # counts. Locks the fix so the module and this check can never drift.
          heartbeat-trusted-context = import ./tests/heartbeat-trusted-context.nix { inherit pkgs; };

          # Sancta membrane guard + relay invariants: failed turns retain the
          # cursor, successful turns commit once, and truncation never replays.
          sancta-membrane = import ./tests/sancta-membrane.nix { inherit pkgs; };

          # Doctrine guard branch coverage. Every case asserts a NON-ZERO exit
          # and the specific message: a guard that cannot be shown to fail is
          # the 2026-07-21 silent loss with better paperwork.
          sancta-doctrine-guard = import ./tests/sancta-doctrine-guard.nix { inherit pkgs; };

          # The SOC alarms' rules (modules/services/soc-vigil-alarms.py), both
          # arms each: a login touching agenix/sudoers fires, a service read or
          # the activation's sudoers rewrite does not; a ban on 100.64.x fires,
          # one on a public IP does not; a blind engine is red, never clean.
          soc-vigil-alarms = import ./tests/soc-vigil-alarms.nix { inherit pkgs; };
          unifi-syslog = import ./tests/unifi-syslog.nix { inherit pkgs; };
          host-github-credential = import ./tests/host-github-credential.nix { inherit pkgs; };
          # The same suite against the Pi's package set (vendor nixpkgs, gh
          # 2.83): rpi5-full runs the pre-2.106 launcher variant (its own git
          # patch and validator), which the root-nixpkgs instance never builds.
          host-github-credential-pi = import ./tests/host-github-credential.nix {
            pkgs = nixos-raspberrypi.inputs.nixpkgs.legacyPackages.x86_64-linux;
          };
          # The Pi's own tools come from the Pi's package set (vendor nixpkgs),
          # not the root one: a root-nixpkgs build drags a second glibc and
          # build inputs (shellcheck for agenix) that the 4 GB Pi may have to
          # compile. Eval-only: compares derivation paths.
          pi-vendor-packages =
            let
              inherit (nixpkgs) lib;
              pi = self.nixosConfigurations.rpi5-full;
              piPkgs = pi.pkgs;
              installed = pi.config.environment.systemPackages;
              expected = {
                agenix = piPkgs.callPackage "${agenix}/pkgs/agenix.nix" { };
                ralphex = piPkgs.callPackage ./pkgs/ralphex.nix { };
                agterm-zmx-host = piPkgs.callPackage ./pkgs/agterm-zmx-host.nix { zmx = piPkgs.unstable.zmx; bash = piPkgs.unstable.bash; };
              };
              found = name: map (p: p.drvPath) (builtins.filter (p: lib.getName p == lib.getName expected.${name}) installed);
              bad = lib.filter (name: found name != [ expected.${name}.drvPath ]) (lib.attrNames expected);
            in
            if bad == [ ] then pkgs.runCommand "pi-vendor-packages" { } "touch $out"
            else builtins.throw "FAIL: rpi5-full packages not built from the Pi's nixpkgs: ${builtins.toJSON bad}";
          soc-audit-vm = import ./tests/soc-audit-vm.nix { inherit pkgs; };
          soc-sessions-vm = import ./tests/soc-sessions-vm.nix { inherit pkgs; };
          # The pinned Claude Code itself, against the rules the hosts set.
          claude-code-policy-vm = import ./tests/claude-code-policy-vm.nix {
            inherit pkgs;
            claudeCode = claude-code.packages.x86_64-linux.default;
            rootSettings = self.nixosConfigurations.sancta-choir.config.home-manager.users.root.programs.claude-code.extraSettings;
          };

          # The absence guard's clock, driven in BOTH directions against the
          # unit's REAL ExecStart: a quiet producer must turn the unit red, and
          # an all-fresh house must leave it green. module-eval proves the unit
          # is wired; only this proves the wiring translates a guard exit code
          # into an alarm. Includes the cadence relation (a timer slower than
          # the guard's own max_age would manufacture the very staleness it
          # reports) — a relation across two repos that eval cannot see, since
          # producers.json lives on a LUKS volume no build sandbox can read.
          sancta-absent-guard = import ./tests/sancta-absent-guard.nix {
            inherit pkgs self;
          };

          # The SOC page's promotion rule, driven against the unit's REAL
          # wrapper: a refused or missing page must never replace the served
          # one, and only a fully passed pair is promoted.
          sancta-soc-page = import ./tests/sancta-soc-page.nix {
            inherit pkgs self;
          };

          # The gallery's tailnet bind probe, exercised against real sockets.
          # module-eval proves the unit is ordered after tailscaled; this proves
          # the probe tells "address not here yet" apart from every other
          # bind failure, which is the only part that can be silently wrong.
          sancta-gallery-bind-probe = import ./tests/sancta-gallery-bind-probe.nix { inherit pkgs; };

          # Store-reference existence for sancta unit scripts (2026-08-07, widened
          # 2026-08-19, narrowed 2026-08-20 when sancta-claw/hermes-claw/
          # zero-kuzea were retired — see docs/retired.md): dry-build was green
          # while `switch` failed 127 on `coreutils/bin/hostname` (hostname is
          # not in coreutils). `${pkg}/bin/X` is a string Nix never dereferences
          # until it RUNS — invisible to eval and build. This realises each
          # sancta unit's ExecStart scripts on the one remaining x86_64-linux
          # host (sancta-choir) and asserts every store path they reference
          # exists, catching that class in CI instead of at switch. rpi5/rpi5-full
          # (aarch64-linux) are named but not realised — no aarch64 builder here
          # or in CI; see tests/unit-script-refs.nix for the honest limit.
          unit-script-refs = import ./tests/unit-script-refs.nix {
            inherit pkgs nixpkgs self;
          };

          # Declared-contract check for the OTHER half of the same bug class:
          # ExecStart pointing OUTSIDE /nix/store entirely (e.g. a script on
          # the LUKS soul volume), where unit-script-refs.nix's realise-and-
          # grep approach cannot apply — there is no store derivation to
          # realise. sancta-statusline-refresh exited 127 on every tick (PR
          # #564) because its `path=` didn't include bash, its own shebang
          # interpreter. This is a pure eval-time check (no build sandbox can
          # read the soul-volume script — proven, see the file header) over a
          # committed, hand-written contract (tests/execstart-path-
          # contracts.nix); a runtime probe on sancta-choir (wq-tick, INDEX
          # repo, committed separately) verifies that contract still matches
          # the real script. Because it needs no realisation, unlike
          # unit-script-refs.nix, it evaluates all three hosts for real,
          # including both aarch64 ones this repo has no builder for.
          execstart-path-contract = import ./tests/execstart-path-contract.nix {
            inherit pkgs nixpkgs self;
          };

          # NOTE: the declarative n8n VM test (#42) deliberately lives under
          # packages.<system>.n8n-declarative-test. Its uncached n8n source build
          # and VM previously killed the Check runner. "Build x86_64 Configs"
          # frees disk first and runs the n8n test as a dedicated step with a
          # pull-request path filter, alongside the unconditional flake VM checks.
        };

      # aarch64-linux checks: only the architecture-independent, cheap
      # guards that are also meaningful on the actual deploy
      # host. `heartbeat-trusted-context` is re-exposed here (same fixture,
      # same shared .jq — no drift) so the guard for the tick, which runs
      # on rpi5-full (aarch64), can be built NATIVELY on the Pi without
      # x86_64 emulation. CI still exercises it on the x86_64 runner.
      checks.aarch64-linux =
        let
          pkgs = nixpkgsFor.aarch64-linux;
        in
        {
          heartbeat-trusted-context = import ./tests/heartbeat-trusted-context.nix { inherit pkgs; };
          sancta-membrane = import ./tests/sancta-membrane.nix { inherit pkgs; };
          sancta-doctrine-guard = import ./tests/sancta-doctrine-guard.nix { inherit pkgs; };
          sancta-gallery-bind-probe = import ./tests/sancta-gallery-bind-probe.nix { inherit pkgs; };
          kindle-reader = import ./modules/services/kindle-stub/reader.nix { inherit pkgs; };
        };

      # Apps - makes packages runnable with `nix run`
      apps = forAllSystems (system: {
        # Default app (what runs with `nix run github:user/repo`)
        default = self.apps.${system}.install;

        # Fresh installation
        install = {
          type = "app";
          program = "${self.packages.${system}.install}/bin/nixos-install";
        };

        # Deployment/updates
        deploy = {
          type = "app";
          program = "${self.packages.${system}.deploy}/bin/nixos-deploy";
        };

        # Bootstrap for remote systems
        bootstrap = {
          type = "app";
          program = "${self.packages.${system}.bootstrap}/bin/nixos-bootstrap";
        };
      });
    };
}
