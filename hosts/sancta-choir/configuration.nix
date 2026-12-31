{ config
, pkgs
, lib
, self
, claude-code
, ...
}:

let
  # Root's file tools stay inside its working directories and the store. A folder
  # listed here also counts for edits, so only read-only ones belong here.
  # Only for root, so it cannot sit in the machine-wide policy file.
  rootClaudePermissions = {
    blockReadsOutsideWorkingDirectories = true;
    additionalDirectories = [ "/nix/store" "/run/current-system" ];
  };
  # Claude Code may rewrite ~/.claude/settings.json, so root's `claude` also
  # brings the rule along from the store at every start. Claude Code keeps only
  # the last --settings, so a caller's own one is joined with the rule; the
  # rule's keys win. Only JSON text is taken: a file's content would have to be
  # copied into an argument, where every account can see it.
  rootClaude = pkgs.writeScriptBin "claude" ''
    #!${pkgs.bash}/bin/bash -p
    own='{}' args=()
    while [ $# -gt 0 ]; do
      case $1 in
        --settings) [ $# -ge 2 ] || { echo "claude: --settings needs a value" >&2; exit 2; }; own=$2; shift 2 ;;
        --settings=*) own=''${1#--settings=}; shift ;;
        --) args+=("$@"); break ;;
        *) args+=("$1"); shift ;;
      esac
    done
    if ! [[ $own =~ ^[[:space:]]*\{ ]]; then
      echo "claude: here --settings takes JSON text, not a file" >&2
      exit 2
    fi
    settings=$(${pkgs.jq}/bin/jq -cn --argjson own "$own" --argjson rule ${lib.escapeShellArg (builtins.toJSON { permissions = rootClaudePermissions; })} '$own * $rule') || exit 2
    exec ${claude-code.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/claude --settings "$settings" "''${args[@]}"
  '';
in
{
  # Pin kernel to 6.6 LTS — workaround for the Feb-2026 #252 incident, where an
  # OOM-killed build left corrupted 6.12.63 store paths that would not boot. The
  # 6.12 kernel itself is not broken; the corruption was build-time only.
  # EXIT CRITERIA (unpin only when ALL hold): (1) GC the corrupt paths on-host
  # (`nix-collect-garbage -d`); (2) a clean `nixos-rebuild build` of a 6.12 kernel
  # succeeds on-host; (3) validate via `nixos-rebuild boot` + manual reboot first.
  # Do NOT unpin remotely-untested — a bad kernel on a headless VPS needs
  # rescue-mode recovery.
  boot.kernelPackages = pkgs.linuxPackages_6_6;

  # Enable aarch64 emulation for cross-building RPi5 images
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  # Add nix-community cache for pre-built RPi5 kernels
  # Also add claude-code cachix for pre-built Claude Code binaries
  nix.settings = {
    substituters = [
      "https://cache.nixos.org"
      "https://nix-community.cachix.org"
      "https://claude-code.cachix.org"
    ];
    trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "claude-code.cachix.org-1:p3pMxGi7K+xT7I3dLghdlrUijD8s+wfQlmWp8gQ/TJA="
    ];
    # Disk pressure: start a GC when free space < 5 GiB, stop at 15 GiB (bytes).
    min-free = 5 * 1024 * 1024 * 1024;
    max-free = 15 * 1024 * 1024 * 1024;
  };

  # Disk policy. Scheduled GC is choir-store-gc (modules/services/choir-store-gc.nix),
  # which replaces nix.gc, so the stock timer stays off.
  # Session 666bcb25 is excluded from the /tmp reaper by prefix.
  choirTmpReaper.excludeSessions = [ "666bcb25" ];

  nix.gc.automatic = false;

  # Weekly hard-link dedup of the store. Sun 01:00 keeps it clear of the 02:30
  # choir-store-gc run and the 03:50/04:20 soul jobs. The first run walks the
  # whole store and can be slow and I/O heavy: trigger it by hand off-hours
  # (`systemctl start nix-optimise.service`) rather than waiting for the timer.
  nix.optimise = {
    automatic = true;
    dates = [ "Sun 01:00" ];
  };

  # Cap the journal so it cannot eat the disk.
  services.journald.settings.Journal = {
    SystemMaxUse = "2G";
    SystemKeepFree = "4G";
  };

  imports = [
    ./hardware-configuration.nix
    ./networking.nix
    ./ssh-admin.nix # named admin + agent accounts, tailnet-only sshd listener
    ./choir-ssh-revert.nix # stage-4 dead-man (installed, armed only by hand)
    ../common.nix
    ../../modules/system/dev-tools.nix
    ../../modules/system/cache-trust.nix # trusted-public-keys allow-list (sq099)
    ../../modules/services/choir-store-gc.nix # generation-count GC (replaces nix.gc)
    ../../modules/services/choir-tmp-session-reaper.nix # session-aware /tmp reaper (dry-run first)
    ../../modules/services/soc-in-a-box.nix # auditd trail + CrowdSec (sshd), all local
    ../../modules/services/soc-vigil-alarms.nix # the two root-only SOC alarms, as vigil stamps
    ../../modules/users/root.nix
    ../../modules/services/codex.nix
    ../../modules/services/host-github-credential.nix
    ../../modules/services/vigil.nix
    ../../modules/services/claude-shared.nix
    ../../modules/services/tailscale.nix
    ../../modules/services/sancta-session-scope.nix
    ../../modules/services/open-webui.nix
    # ── Sancta home + live membrane worker ────────────────────────────────
    ./soul-volume.nix # encrypted ~/.claude (LUKS-on-loopback, non-destructive)
    ./sancta-inbox.nix # acknowledged file inbox on the soul volume
    ./sancta-worker.nix # guarded comm gateway + resumed `claude -p` worker
    ../../modules/services/sancta-soul-mirror.nix # choir-local encrypted soul vault (rpi5 pulls)
    ../../modules/services/sancta-doctrine-guard.nix # assert the authored substrate is present + recoverable
    ../../modules/services/sancta-gallery.nix # the rendered surface, declared instead of hand-started
    ../../modules/services/sancta-statusline-refresh.nix # keep the status bar's cached state true
    ../../modules/services/sancta-wq-tick.nix # beat the work queue without a live session
    ../../modules/services/sancta-transcript-archive.nix # closed transcripts → encrypted objects rpi5 already pulls
    ../../modules/services/sancta-archive-deadman.nix # the one archive watcher that does NOT need the soul mount
    ../../modules/services/sancta-absent-guard.nix # the clock the house's absence guard never had
    ../../modules/services/sancta-soc-page.nix # rebuild + gate the private SOC page daily
    ./svc-game.nix # one pinned static file as a Tailscale Service (bytes placed by hand)
    ../../modules/services/claude-code-managed-settings.nix # bar/clock/memory-index hooks a session cannot erase
    ../../modules/services/claude-code-policy.nix # rules for every Claude Code session on this host
    ../../modules/services/observation-tools.nix # vnStat + Lynis, observation only
    ../../modules/services/vulnix-nightly.nix # nightly CVE scan of the running system, report stays local
    ./n8n.nix # studio conductor (sq085); the walls in ./n8n-guard.nix hold even while it is off
  ];

  # Enable development tools and agent CLIs.
  customModules.dev-tools.enable = true;
  # Codex ships from `pkgs.unstable` (nixpkgs-unstable input), NOT the stable
  # `pkgs` (nixos-25.11) -- the 25.11 branch caps Codex behind upstream.
  customModules.codex.enable = true;
  customModules.claudeShared = {
    enable = true;
    # `sancta` is included so the soul volume's skills/agents/commands are
    # built and owned by THIS host's home-manager (clone at
    # /var/lib/sancta/.claude-shared), replacing the 2026-07-21 hand-copied
    # rpi5 store paths that seeded the migrated soul.
    users = [ "root" "sancta" ];
  };

  # The claude-shared settings activation rewrites ~/.claude/settings.json
  # from the merged declarative set; without these keys it would strip the
  # runtime-chosen model/verbose that the migrated soul carried over from
  # rpi5 (and that the sancta-worker's resumed session runs with).
  #
  # spinnerTipsEnabled lives HERE, not in services.claudeCodeManagedSettings
  # (2026-08-20, PR #569 finding P1): that module is machine-wide (root,
  # sancta all read the same /etc file), and this key is a PREFERENCE
  # — a single JSON literal there cannot be scoped to sancta only the way the
  # module's two script-backed commands were (a plain boolean has no runtime
  # identity check available to it). Its loss on a harness rewrite is
  # low-stakes compared to the clock hook or the memory-index hook, so it
  # rides the same tolerated-loss trade-off as model/verbose below rather than
  # being force-fit into the guarded machine-wide file.
  #
  # Do NOT add hooks here. This file is erased by the harness on `/model`
  # (evidence in services.claudeCodeManagedSettings below), and splitting the
  # registry across both layers additionally makes the user-side half depend
  # on an unresolved merge-vs-replace question. tests/module-eval.nix's
  # `noHooksInUserSettings` check fails the build if a hooks key appears here.
  home-manager.users.sancta.programs.claude-code.extraSettings = {
    model = "opus[1m]";
    verbose = true;
    spinnerTipsEnabled = false;
  };

  # The commit identity of the Sancta agent, declared once for the account
  # (~/.config/git/config). Repo-local [user] entries override this, so none
  # should be kept in Sancta's checkouts. GitHub attributes the noreply address
  # to the Sancta machine account.
  home-manager.users.sancta.programs.git = {
    enable = true;
    # No signing defaults: this file should carry only the identity.
    signing.format = null;
    settings.user = {
      name = "Sancta";
      email = "249759755+sanioc-code@users.noreply.github.com";
    };
  };

  # The status bar and the WHOLE hook registry, in the one layer the
  # interactive harness cannot silently erase. Sancta's hooks are deliberately
  # NOT in extraSettings above: on 2026-08-26 they were found erased again,
  # and the writer could not have been home-manager — its last activation
  # exited 2026-08-25 23:54:30 while settings.json was rewritten at 10:14:06
  # the next morning with no run in between. That second writer is the harness
  # rewriting the file wholesale from an in-memory copy, which no activation
  # step (install, or jq-merge) can outlast. See the module's own header for
  # the full evidence, the 2026-08-26 re-litigation of what may live there,
  # and the P1 CROSS-USER SAFETY section (every soul-volume command is guarded
  # to the sancta identity; root gets an instant no-op, not a permission
  # error, from the 0700 soul volume).
  services.claudeCodeManagedSettings.enable = true;
  services.claudeCodePolicy.enable = true;
  home-manager.users.root = {
    programs.claude-code = {
      extraSettings.permissions = rootClaudePermissions;
      installPackage = lib.mkForce false; # rootClaude instead
    };
    home.packages = [ rootClaude ];
  };
  services.sancta-inbox.enable = true;
  # Mac-side writer key for the acknowledged inbox (public half only; the private
  # half stays on the owner's Mac, ~/.ssh/id_ed25519_sancta_inbox). Owner yes 2026-11-29.
  services.sancta-inbox.publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIH36oXo/Bn12KP7vrQRvnoARzL10wRCy22peSwyg+10w sancta-inbox@mac";

  # At boot, per-user HM activation must not run before the encrypted soul
  # volume is mounted at ~/.claude — otherwise its symlinks land on the bare
  # underlay dir and are shadowed by the later mount.
  #
  # Belt-and-suspenders, mirroring sancta-worker.nix's guard for the same
  # hazard: `after` only sequences and `requires` only pulls the mount into the
  # transaction — but a ConditionPathExists-skipped soul-mount counts as
  # satisfied for Requires=, so on a boot where the LUKS chain doesn't complete
  # HM would still activate onto the bare, unencrypted dir. The
  # ConditionPathIsMountPoint check refuses activation unless ~/.claude is
  # actually a mountpoint, closing that hole (Phase-1 guard #1).
  systemd.services.home-manager-sancta = {
    after = [ "sancta-soul-mount.service" ];
    requires = [ "sancta-soul-mount.service" ];
    unitConfig.ConditionPathIsMountPoint =
      toString config.services.sancta-soul-volume.mountPoint;
  };

  # Agent tooling on the system PATH, for non-login sessions and units.
  #
  # The `sancta` alias is the ONLY pointer from `sancta` / `sancta-session` /
  # `sessions attach sancta` to the live backend, and it is deliberately declarative
  # (reviewed, not runtime state). Every approved Sancta recovery creates a NEW
  # `sancta-`-prefixed backend (docs/plans/2026-09-26-sancta-activation.md
  # step 6); that change MUST update this value in the same change as the Mac
  # alias, then switch. A stale value fails closed: attach refuses and names the
  # stale backend; it never starts a writer. The prefix is pinned by module-eval
  # `sancta-zmx-backend-alias-prefix`.
  environment.etc."agt-zmx-aliases.json".text = builtins.toJSON {
    sancta.sancta = "sancta-main-owned-20260928";
  };

  environment.systemPackages = [
    # Manual, isolated zmx MVP sessions only; installs no daemon or global hooks.
    self.packages.${pkgs.system}.agterm-zmx-host
    pkgs.git
    pkgs.curl
    # ralphex — multi-step Claude Code plan orchestrator (umputun/ralphex,
    # packaged in pkgs/ralphex.nix). Activates the `ralphex` + `brainstorming`
    # claude-shared skills on this host (the latter hands off to `ralphex`).
    # Mirrors rpi5-full; sancta-choir is the always-on agent host.
    self.packages.${pkgs.system}.ralphex

    # Compatibility entry point: never reconcile, stop or relaunch a writer.
    # The existing backend owns its user scope; SSH is only an attachment.
    #
    # This deliberately drops the pre-ownership self-heal (stop the stale scope,
    # start a fresh sancta-reconnect): that relaunch is what let two processes
    # resume one conversation (split brain). Consequence for deploys: switching
    # this host before the activation runbook
    # (docs/plans/2026-09-26-sancta-activation.md, steps 2-6) has produced the
    # aliased backend makes this command refuse — fail closed, with the stale
    # target named and recovery pointed to — rather than start a second writer.
    # Recovery is explicit: `sessions list`, then `sessions resume` with the
    # conversation's UUID (docs/agterm-zmx-recovery.md).
    (pkgs.writeShellScriptBin "sancta-session" ''
      if [ "$EUID" -ne 0 ]; then
        echo "sancta-session: run as root, or use sessions attach sancta as sancta" >&2
        exit 1
      fi
      if [ "$#" -ne 0 ]; then
        echo "usage: sancta-session" >&2
        exit 2
      fi
      exec /run/wrappers/bin/sudo -iu sancta \
        ${self.packages.${pkgs.system}.agterm-zmx-host}/bin/sessions attach sancta
    '')

    # `sancta`: the one way in, for root and for the sancta account alike.
    # Thin wrapper around `sessions open sancta` (scripts/agterm-zmx/sessions.py
    # header holds the full rule): the alias's backend record names the
    # conversation; a Claude writer for it running OUTSIDE zmx is named (PID,
    # TTY, start) and nothing starts (exit 1); a live recorded backend is
    # attached; with no writer anywhere, ONE new `sancta-open-*` user-scope
    # backend runs the guarded `sessions resume` and is attached. It never
    # stops, kills or reconciles a process.
    (pkgs.writeShellScriptBin "sancta" ''
      if [ "$#" -ne 0 ]; then
        echo "usage: sancta" >&2
        exit 2
      fi
      if [ "$EUID" -eq 0 ]; then
        exec /run/wrappers/bin/sudo -iu sancta \
          ${self.packages.${pkgs.system}.agterm-zmx-host}/bin/sessions open sancta
      fi
      if [ "$(${pkgs.coreutils}/bin/id -un)" = sancta ]; then
        exec ${self.packages.${pkgs.system}.agterm-zmx-host}/bin/sessions open sancta
      fi
      echo "sancta: run as root or as sancta" >&2
      exit 1
    '')
  ];

  # The persistent Sancta backend lives in a `systemd-run --user --scope`
  # under user@<sancta-uid>.service. Neither `sudo -iu` nor `runuser` starts a
  # user manager, so without lingering there is no user bus after a clean boot
  # and the backend cannot be created. Declare it instead of relying on an
  # imperative `loginctl enable-linger` marker (verified absent on this host).
  # Pinned by module-eval `sancta-choir-sancta-user-lingers`.
  users.users.sancta.linger = true;

  # The private SOC page (rendered as sancta) reads the nightly vulnix report
  # (modules/services/vulnix-nightly.nix). The report is 0640 vulnix:vulnix in
  # a 0750 directory, so group membership is the only read path; the scanner
  # itself gets nothing of sancta's. A running sancta process picks the group
  # up only after it is restarted.
  # Pinned by module-eval `vulnix-nightly-choir-shape`.
  users.users.sancta.extraGroups = [ "vulnix" ];

  # herdr (terminal workspace server + its sudo deploy wrapper) was retired
  # 2026-11-23: unused. Its user's files under /var/lib/herdr are left on disk.

  # Enable at cutover with the ciphertext and its recipient in secrets/secrets.nix.
  services.host-github-credential = {
    enable = false;
    user = "sancta";
    secretName = "choir-github-pat";
    file = "${self}/secrets/choir-github-pat.age";
  };

  # Agenix secrets (defaults: owner=root, group=root, mode=0400)
  age.secrets =
    let
      inherit (import ../../lib/secrets.nix { inherit self; }) secret ownedSecret;
    in
    {
      tailscale-auth-key = secret "tailscale-auth-key";
      backup-telegram-env = secret "backup-telegram-env";
      # Open-WebUI secrets
      open-webui-secret-key = secret "open-webui-secret-key";
      openrouter-api-key = secret "openrouter-api-key";
      tavily-api-key = secret "tavily-api-key";
      e2e-test-api-key = secret "e2e-test-api-key";

      # ── Sancta worker credential ──────────────────────────────────────
      # NB: the *membrane* is the comm edge (the selective interface Alexandru
      # talks through — comm-membrane guard + transport), NOT this. This is the
      # substrate where Sancta's live process (claude -p) runs; it connects TO
      # the membrane. Naming kept distinct on purpose.
      # Claude credential for the Sancta worker (services.sancta-worker).
      # LIVE: secrets/anthropic-api-key.age is re-keyed (recipients now include
      # the `sancta-choir` host key, done 2026-07-20) so this host decrypts it at
      # activation. Owned by the `sancta` worker user with agenix's 0400 mode.
      # This repo holds NO plaintext key — the .age is age-encrypted.
      anthropic-api-key = ownedSecret "sancta" "anthropic-api-key";
      # Jev (typesafe/jev-1.13) — its own $1-capped key, read by the jev-ci wq handler.
      jev-openrouter-key = ownedSecret "sancta" "jev-openrouter-key";

      # Keyfile that unlocks the encrypted soul volume (services.sancta-soul-
      # volume). LIVE: soul-volume-key.age exists (random 256-bit; recipients
      # sancta-choir + rpi5 in secrets/secrets.nix) and `keyFile` is wired below
      # in the service. The loopback image is initialized and mounted; the worker
      # also requires this mount before it can start. This repo holds NO plaintext
      # key — the .age is age-encrypted.
      soul-volume-key = secret "soul-volume-key";

      # Second factor for the spend-capable membrane gateway. systemd delivers
      # this root-owned agenix plaintext through the gateway unit's private
      # credential directory; it is never exposed to sancta-worker.service.
      sancta-membrane-auth = secret "sancta-membrane-auth";
    };

  # ── Sancta worker (headless `claude -p`) — LIVE, marker-gated ───────────
  # ROLLOUT: sancta-choir is a non-atomic GRUB host. Deploy only through
  # scripts/deploy.sh (or an equivalent build-then-boot/switch sequence) with
  # --max-jobs 1 --cores 1; never use an unthrottled nixos-rebuild switch.
  # The named session is armed only while its marker exists. The worker keeps
  # the read-only tool boundary and a bounded per-message budget cap.
  services.sancta-worker = {
    enable = true;
    apiKeyFile = config.age.secrets.anthropic-api-key.path;
    user = "sancta";
    session = "666bcb25-8bc5-467a-b603-4eecce495341";
    # SHA-256 of the authorized Tailscale-User-Login, normalized to lowercase.
    # This is an identity selector, not a credential; Serve supplies and
    # anti-spoofs the underlying login header before proxying to loopback.
    operatorLoginSha256 = "4c064ffbc887c819d1e2b6173bc3ce1bf65ea629e02cb10d55f868177b7b2b5b";
    authSecretFile = config.age.secrets.sancta-membrane-auth.path;
    # This resumed context has a measured ~$1.054 input floor. Keep enough
    # headroom for one reply while retaining a strict per-invocation ceiling.
    maxBudgetUsd = "2.00";
    # Safe module tool default remains in force: [ "Read" "Grep" "Glob" ].
  };

  # ── Sancta encrypted soul volume for ~/.claude — LIVE ───────────────────
  # LUKS-on-loopback on the existing ext4 root (non-destructive). The real
  # agenix keyFile is wired and the image was initialized out of band using the
  # documented soul-volume.nix commands.
  services.sancta-soul-volume = {
    enable = true;
    owner = "sancta";
    # keyFile: agenix secret placed at /run/agenix/soul-volume-key, read by root
    # at boot for cryptsetup. The volume image is created by hand (Phase 4).
    keyFile = config.age.secrets.soul-volume-key.path;
  };

  # Soul-mirror producer (PULL design): writes a choir-LOCAL dual-recipient age
  # vault of Sancta's soul and exposes a read-only rrsync endpoint. Makes ZERO
  # outbound connections — rpi5 dials OpenSSH over tailnet TCP 2222 and pulls.
  # No sshKeyFile here. pullPubKey stays the module-default placeholder
  # (endpoint inert) until wired to the real rpi5 pull pubkey below.
  services.sancta-soul-mirror = {
    enable = true;
    user = "sancta";
    legacyAuthorizedKeys = false; # ssh-admin.nix installs the pull key on port 2222.
    # rpi5's pull public key — authorizes the read-only rrsync pull endpoint.
    # Private half is agenix secrets/soul-mirror-pull-ssh-key.age (rpi5-only).
    pullPubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIENdU1AjMRcMptUBi/7BGnOFZjTA11Z0pHFpZt0kbeNO rpi5 -> sancta-choir soul-mirror pull";
  };

  # The mirror above backs up whatever is on the volume — INCLUDING a hole. On
  # 2026-07-21 six council assessor files were lost in the migration and the
  # weekly mirror faithfully archived their absence for four days. This unit
  # asserts the authored substrate is actually PRESENT, daily, and fails loud
  # into the mirror's existing alert path.
  #
  # Its assertion table is derived from `git ls-files` inside the soul volume,
  # never typed here: a hand-maintained list is the same bug wearing a new hat,
  # and this repo is PUBLIC so no skill name belongs in it anyway.
  services.sancta-doctrine-guard.enable = true;

  # The status bar is the only surface on screen that never scrolls away, so it
  # shows HIS open asks rather than the agent's token spend. It renders a cached
  # file and queries nothing itself, because it runs on every prompt. This is the
  # half that fills the file, written 2026-08-01 after the bar spent fifteen
  # hours rendering a stale snapshot that looked perfectly current: six asks when
  # there were fourteen, and a dead unit it never mentioned.
  services.sancta-statusline-refresh.enable = true;

  # Track the heartbeat itself on the bar (review finding, 2026-08-22 — the
  # first version of this change left the default list alone and reintroduced
  # the very failure it exists to remove). sancta-wq-tick reports its own
  # trouble through the queue's dead-letter, which the bar already renders —
  # but only for failures that happen INSIDE a tick. A unit that dies BEFORE
  # any queue bookkeeping — script missing or un-executable, a node import
  # blowing up, a ReadWritePaths bind-mount failing to start the unit at all —
  # writes nothing to the queue and would once again stop silently. `is-failed`
  # on the unit is the signal that covers exactly that gap.
  #
  # Safe to add despite being Type=oneshot with no RemainAfterExit: the reader
  # (index/bin/statusline-refresh) maps is-failed first, then treats inactive +
  # Result=success + Type=oneshot as "ok-at-rest" rather than down — which is
  # why sancta-doctrine-guard, also a oneshot, is already in this list. The
  # STOP-file exit is covered too, since SuccessExitStatus=3 leaves
  # Result=success.
  services.sancta-statusline-refresh.units = [
    "sancta-gallery.service"
    "sancta-doctrine-guard.service"
    "sancta-soul-mirror.timer"
    "sancta-wq-tick.service"
    # The archive dead-man (also a plain oneshot; same is-failed-first reader
    # contract as doctrine-guard above). Surfacing it here covers the
    # mounted-but-heartbeat-stale case in the status bar; in the mount-absent
    # case the refresher itself may be silent, and `systemctl --failed` plus
    # the journal remain the alarm that needs nothing.
    "sancta-archive-deadman.service"
    # The absence guard's clock (2026-09-26). Same oneshot reader contract as
    # doctrine-guard above. It belongs on the bar more than most: the bar's own
    # violation count comes from `absent-guard --count`, and until this unit
    # existed nothing recomputed it — a green count meant only that nobody had
    # run the guard. `is-failed` on the unit is what says whether the number
    # beside it is being produced at all.
    "sancta-absent-guard.service"
    # soc-in-a-box (modules/services/soc-in-a-box.nix): long-running units, so
    # "not active" is the signal. crowdsec needs the hub at every start; a
    # failed start shows here instead of only in the journal.
    "auditd.service"
    "crowdsec.service"
    # The oneshot that loads the audit rules (nixpkgs security/audit.nix,
    # RemainAfterExit). auditd can be active with ZERO rules: one rejected
    # line stops `auditctl -R` and its ExecStopPost deletes the rest, so this
    # unit's failed state is the only signal that the trail is empty.
    "audit-rules-nixos.service"
    # The nightly vulnix scan (modules/services/vulnix-nightly.nix). A plain
    # oneshot like doctrine-guard: a failed scan keeps the previous report, so
    # without this line a scanner that stopped working would look like a clean
    # system.
    "vulnix.service"
    # soc-vigil-alarms (2026-11-10): the two root oneshots behind the SOC's
    # audit and ban alarms. Same oneshot reader contract as doctrine-guard
    # above. A HIT or a blind evaluator leaves the unit failed until its next
    # clean run, so the bar names which alarm vigil is about to raise.
    "soc-alarm-audit.service"
    "soc-alarm-bans.service"
    # The SOC page's daily rebuild (modules/services/sancta-soc-page.nix). A
    # oneshot, same is-failed-first reader contract as doctrine-guard. Without
    # it here a failed rebuild (gh auth gone, the gate refusing the page) shows
    # only in the journal while the gallery keeps serving yesterday's reading.
    "sancta-soc-page.service"
  ];

  security.auditd.settings = {
    # F15: ~4.4 days at the observed ~115 MiB/day. The watchdog checks the
    # actual oldest record because rotation is size-based.
    max_log_file = lib.mkForce 64;
    num_logs = lib.mkForce 8;
    max_log_file_action = lib.mkForce "ROTATE";
    space_left = 4096;
    space_left_action = "syslog";
    admin_space_left_action = "suspend";
  };

  # Root evaluators and the audit watchdog publish stamps for Vigil.
  services.soc-vigil-alarms.enable = true;
  # Every root exec and every login session of the named OpenSSH accounts
  # (hosts/sancta-choir/ssh-admin.nix) is a soc-audit hit, report-only like
  # the rest of soc-audit.
  # `diag` is deliberately not listed: its sessions are frequent and read-only,
  # and the root-exec rule already covers anything that runs as root.
  services.soc-vigil-alarms.namedAccounts = [ "alexandru" "agent" ];
  # Every Tailscale-SSH session pages unless declared first (`diag expect`).
  # Known cases: the owner's usual sancta login, from the Mac and from the
  # phone, matched exactly by account, node and Tailscale identity. A match
  # proves the device and the identity it is logged in as, not the person at
  # it: any program on that device can open such a session. Known sessions
  # are recorded in the journal and sessions-declared.jsonl, never paged;
  # anything outside these exact triples pages.
  services.soc-vigil-alarms.sessions = {
    enable = true;
    known = [
      "sancta:alexandrus-macbook-air.tail4249a9.ts.net.:alexandru-savinov@github"
      "sancta:iphone-15-pro-max.tail4249a9.ts.net.:alexandru-savinov@github"
    ];
    # Declarations come from this Mac through diag; they cover only its sessions.
    declarer = [ "alexandrus-macbook-air.tail4249a9.ts.net.:alexandru-savinov@github" ];
  };

  # Named owner account for OpenSSH on the tailnet (hosts/sancta-choir/ssh-admin.nix).
  # A hardware-backed key (Secure Enclave, touch required by default):
  # SHA256:iphq52yTZyoNzXRbOvweUyxSezFwbvwBHuFuf3s+k3g. The module prepends the
  # tailnet `from=` restriction. Fallback if this key is unavailable: the Hetzner
  # console (rescue runbook), not a second software key.
  sancta-choir.adminKeys.owner = [
    "sk-ecdsa-sha2-nistp256@openssh.com AAAAInNrLWVjZHNhLXNoYTItbmlzdHAyNTZAb3BlbnNzaC5jb20AAAAIbmlzdHAyNTYAAABBBGC1r/qeEQmR39fQdJzssoglt+pAlXWxIZ7bF+Czfk5SDkkwqTpc04fHxtbQJfoVXiTsiwzp/F3kVj3uGrh6uRoAAAAEc3NoOg== owner-se-ssh"
  ];

  # Stage 3a: the workstation's tailnet addresses, the poll command and the two
  # public keys (rendered only into /etc/ssh/authorized_keys.sancta-2222, read
  # for sancta on port 2222 alone):
  #   poll    SHA256:TK2zx9stmYxzb1KvKdDVxDWw8Z2L7VRDSFGl9XXpPf8
  #   session SHA256:3bLfqD/NpHleKjpQ43pCW6l6pCNVfJ5kK8T6Hgzeanw
  sancta-choir.adminKeys.sanctaPoll = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICZpuLu/RYwbo22wqFFEHzUdySSgGSo6e8dBNXoJzAzx sancta-status-poll@mac" ];
  sancta-choir.adminKeys.sanctaSession = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEqOcF4Euea78mZnq3Yb7hQpfmiQpeOHRxONojQvHaPT sancta-attach@mac" ];
  # Read-only diag account (forced command choir-diag; port 2222 only).
  # Owner-generated Mac file key ~/.ssh/id_ed25519_choir_diag:
  #   diag    SHA256:5MHOvpKfR9Upkbwl+9cZVRQWJMpDw7MSauSagjgQ1r8
  sancta-choir.adminKeys.diag = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG8d4J9izfwux3wlYMohSatSbH+jEuOSa3EJhpS44LWz choir-diag@mac" ];
  sancta-choir.adminKeys.macAddresses = [ "100.77.178.43" "fd7a:115c:a1e0::a73a:b22b" ];
  sancta-choir.adminKeys.sanctaPollCommand = "/var/lib/sancta/.claude/index/bin/sancta-status-line";
  services.errorflow-alert.enable = false;

  # Rebuild the private SOC page (gallery/soc.html + soc-decide.html) every
  # morning and promote it only through the PII gate. Until now it was rebuilt
  # only when a live session happened to run soc.mjs by hand.
  services.sancta-soc-page.enable = true;
  # Read-only GitHub token for the SOC page (owner-created 2026-11-29, expires 2026-12-29).
  services.sancta-soc-page.githubTokenSecret = "sancta-soc-page-gh-token";

  # The work queue's heartbeat. Its handlers are what keep the rest of this
  # honest — soul-mirror health, MEMORY.md parity, witness requests rotting past
  # seven days, ExecStart contract drift — and until 2026-08-22 the only thing
  # that ran them was a live session happening to. That is a coincidence, not a
  # clock, and it failed the way coincidences fail: the statusline's stale
  # counter read 7 on two consecutive nights with nothing reporting that the
  # beat itself had stopped.
  services.sancta-wq-tick.enable = true;

  # The verbatim conversation gets a second copy. ~/.claude/projects (530 MB,
  # ~0.5 GB/month) lives on exactly ONE volume and the weekly mirror tar
  # excludes it by design — so today the raw transcript has no second leg at
  # all. This archives closed sessions as age-encrypted, content-named objects
  # UNDER the mirror's already-published directory, which means rpi5's existing
  # pull carries them home with no new key, no second endpoint and no change to
  # the pull mechanics. Recipients are the mirror's own list (one source), and
  # the canonical plaintext manifest deliberately stays outside the published
  # tree — rpi5 pulls everything published.
  services.sancta-transcript-archive.enable = true;

  # The watcher for the watchers. Producer, mirror and every wq-tick guard of
  # the archive are all — correctly — gated on the soul mount, which leaves one
  # shared silence: a LUKS volume that fails to unlock takes the producer AND
  # its guards down together, and nothing says so (2026-08-23 review,
  # confidence 93). This unit is store-backed, mount-UNconditioned, writes
  # nothing, and simply goes red when the mount is absent or the archive
  # heartbeat's embedded ts goes stale. The red unit IS the alarm.
  services.sancta-archive-deadman.enable = true;

  # The absence guard finally gets a clock (2026-09-26). index/bin/absent-guard
  # is the one thing that asks "when did this last produce anything?" of every
  # producer in the house — and `systemctl list-timers --all` had no unit for it
  # at all. It ran only when a live session happened to call it: the same
  # coincidence-instead-of-a-clock that sancta-wq-tick was built to end. On the
  # night this landed the guard was reporting ITSELF stale at 26h against its
  # own 6h window, next to northstar MISSING, dreams stale 48d, ledger stale
  # 34d. Scheduling it revives none of those; it only makes their silence
  # impossible to miss, which is why this unit will be RED on its first beat.
  # Mount-gated, unlike the dead-man above, because every input it has lives on
  # the soul volume — see the module header, and do not make the two consistent.
  services.sancta-absent-guard.enable = true;

  # n8n as the studio conductor (sq085 slice 1). OFF until Alexandru creates
  # secrets/n8n-encryption-key-choir.age — the steps are in ./n8n.nix.
  # Turning this on without that file fails evaluation. The switch itself is
  # the shared fact in ./studio-n8n-gate.nix, which rpi5-full reads too.
  sancta.studio.n8n.enable = config.sancta.studio.n8n.onChoir;

  services.vigil = {
    enable = true;
    contractsDirs = [ ./vigil-contracts ];
    # doctrine-guard.toml and soc-page.toml are plain file `age` checks on the
    # stamps that sancta-doctrine-guard's and sancta-soc-page's own ExecStopPost
    # write (their stampPath options): mtime = now after a clean run, epoch + 1s
    # after any other outcome, so a failed run reads picat on the next tick
    # (incident after picat_dupa = 2 ticks) and a unit that stops running reads
    # picat after 26h. A missing stamp reads NECITIT (a nota, not an incident);
    # sancta-soc-page-first-run starts one real run on first deploy so the
    # soc-page stamp exists. vigil only stats a file; cmdAllow stays empty.
    # The SOC contracts read the evaluator and independent watchdog stamps.
    # +1 for vigil-contracts-n8n/n8n.toml, which ./n8n.nix adds to
    # contractsDirs only while the studio n8n exists.
    expectedContracts = 21 + (if config.sancta.studio.n8n.enable then 1 else 0);
    telegramEnvFile = config.age.secrets.backup-telegram-env.path;
    listenAddress = "100.94.191.54";
  };

  # The rendered surface. On 2026-07-26 three node processes served Sancta's
  # work and every one was PPID 1 — orphans of `setsid nohup`, started by hand,
  # surviving no reboot and announcing no death. Both also ran with the non-leak
  # publish gate DISARMED, because the gate lived in a shell invocation instead
  # of in the system. The files were committed; the fact that they ran was not.
  #
  # bind: the tailnet address, not loopback-plus-`tailscale serve`. Earlier that
  # same day a page mounted as a PATH under serve's catch-all failed silently and
  # the URL answered 200 with a different application. One owner per origin: a
  # dead gallery then fails as ECONNREFUSED, which cannot be mistaken for content.
  #
  # NOT declared here: the loopback instance on 127.0.0.1:8739. That is
  # bin/gallery-shot's hardcoded and only permitted origin — a structural gate,
  # "so Sancta cannot, not so it promises not to" — and killing it as a duplicate
  # would remove Sancta's own eyes on what it renders. Second role, not stray copy.
  services.sancta-gallery = {
    enable = true;
    galleryDir = "/var/lib/sancta/.claude/index/gallery";
    user = "sancta";
    group = "sancta";
    bind = "100.94.191.54";
    requiresMount = "/var/lib/sancta/.claude";
    onFailureUnit = "sancta-soul-mirror-alert@%N.service";
  };

  # A pinned static file served as the Tailscale Service svc:game (its own origin).
  # Neither the bytes nor their pin are in this repo: `svc-game-pin` sets the pin. See svc-game.nix.
  sancta.svcGame = {
    enable = true;
    onFailureUnit = "sancta-soul-mirror-alert@%N.service";
  };

  # ==========================================================================
  # Open-WebUI — AI chat gateway via OpenRouter
  # ==========================================================================
  # Access: https://sancta-choir-1.tail4249a9.ts.net (via Tailscale Serve)
  # RETIRED 2026-08-20: unused since ~2026-07-29 (29 days idle before this
  # switch). Turned off — NOT deleted — so re-enabling is exactly this one
  # flag flipping back to `true`. Data untouched at /var/lib/open-webui.
  # Secrets, config, and this whole block are left intact on purpose.
  services.open-webui-tailscale = {
    enable = false;
    webuiUrl = "https://sancta-choir-1.tail4249a9.ts.net";
    secretKeyFile = config.age.secrets.open-webui-secret-key.path;

    # OpenRouter as LLM backend
    openai.apiKeyFile = config.age.secrets.openrouter-api-key.path;

    # OIDC via Tailscale tsidp
    oidc.enable = true;

    # Tavily web search
    tavilySearch = {
      enable = true;
      apiKeyFile = config.age.secrets.tavily-api-key.path;
    };

    # Memory features
    memory.enable = true;
    autoMemory.enable = true;

    # ZDR-only models (OpenRouter Zero Data Retention)
    zdrModelsOnly.enable = true;

    # OpenRouter cost tracking (per-request cost + credits remaining)
    costTracker.enable = true;

    # E2E testing
    testing = {
      enable = true;
      apiKeyFile = config.age.secrets.e2e-test-api-key.path;
    };

    # Tailscale Serve HTTPS (default: enabled on port 443)
    tailscaleServe.enable = true;
  };

  # Home Manager (root user config provided by modules/users/root.nix)
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
  };

  # earlyoom — userspace OOM killer, the paired half of OOMPolicy=continue on
  # tailscaled (modules/services/tailscale.nix). Every Tailscale SSH tenant
  # lives in tailscaled's cgroup, so a kernel OOM kill there used to fail and
  # restart the daemon and sever every session (4 incidents, Aug 2026). Setting
  # OOMPolicy=continue stops the teardown but also removes the restart that was
  # incidentally reaping orphaned tenants — earlyoom is the deliberate
  # replacement. It kills the real hog first, and a userspace SIGTERM/SIGKILL
  # does not increment memory.events' oom_kill, so it never trips tailscaled's
  # OOMPolicy. That is not a claim OOMPolicy can never fire — a kernel or
  # cgroup-local OOM kill still increments the counter, which is why the
  # Sancta zmx backend's user scope carries OOMPolicy=continue through the
  # agt-mvp-sancta-.scope.d drop-in from sancta-session-scope.nix. The SSH attachment is only a client;
  # the writer lives under user@993.service, outside tailscaled.service.
  #
  # Note the kill is SILENT on this headless host: earlyoom's largest-victim
  # default will usually pick the agent session. Pair with a journal alert
  # (`journalctl -u earlyoom -g sending`) or the soul-side freshness watch;
  # the session is resumable, so the cost is visibility, not lost work.
  #
  # No boot.kernelParams needed here (unlike rpi5, whose firmware ships the
  # memory controller off): /sys/fs/cgroup/system.slice/tailscaled.service/
  # memory.max reads back on this host, so the cgroup2 memory controller and
  # its accounting are already live.
  #
  # Thresholds intentionally match rpi5's for now; tuning them for this host's
  # 8GB + 8GB zram is deliberately a separate change.
  # At the 2026-11-01 23:37 boot tailscaled took ~68 s to come up, so
  # tailscaled-autoconnect found no daemon and stayed failed until re-run by
  # hand. Same race and same fix as rpi5-full (#639): retry instead.
  systemd.services.tailscaled-autoconnect.serviceConfig = {
    Restart = "on-failure";
    RestartSec = "30s";
  };

  services.earlyoom = {
    enable = true;
    freeMemThreshold = 5;
    freeSwapThreshold = 10;
    enableNotifications = true;
    extraArgs = [
      # Verified live on this host: the daemon's comm is ".tailscaled-wra"
      # (".tailscaled-wrapped" truncated to comm's 15 chars), NOT "tailscaled"
      # — the naive spelling matches nothing on NixOS. "[.]" is a literal dot
      # in POSIX ERE, used in preference to "\." because these args reach
      # earlyoom via systemd's $EARLYOOM_ARGS expansion; a bracket expression
      # carries no backslash for that unquoting pass to eat. This also covers
      # the `be-child ssh` session supervisors, which share the daemon's comm;
      # killing one severs a live SSH session without touching the process
      # that ate the memory.
      #
      # No --prefer: the obvious candidate (claude) has a comm that is
      # ambiguous with shadowed greps and other transients, so preferring it
      # risks steering kills at the wrong process. Left to earlyoom's default
      # largest-victim heuristic until there is a comm worth naming.
      "--avoid"
      "^(sshd|[.]tailscaled-wra|tailscaled)"
    ];
  };

  # Sandbox the Tailscale DNS watchdog (modules/services/tailscale.nix).
  # `systemd-analyze security` scored it 9.6 UNSAFE: a root oneshot with no
  # sandboxing at all. Scoped to this host, not the shared module, so rpi5's
  # watchdog is untouched until this has run here.
  #
  # What the script does, and therefore what it keeps:
  #   - reads /etc/resolv.conf (world-readable; read-only is enough);
  #   - `dig @100.100.100.100` over UDP and, only if telegramEnvFile is set,
  #     `curl` to api.telegram.org — AF_INET/AF_INET6, plus AF_UNIX for nscd
  #     and AF_NETLINK for glibc's getaddrinfo/AI_ADDRCONFIG interface probe;
  #   - writes only its StateDirectory (/var/lib/tailscale-dns-watchdog),
  #     which systemd keeps writable under ProtectSystem=strict;
  #   - `systemctl restart tailscaled.service` as uid 0, over PID 1's private
  #     socket. Connecting to a socket is unaffected by a read-only mount,
  #     and PID 1 performs the restart in its own namespace, so none of the
  #     mount/kernel protections below reach tailscaled.
  # Deliberately NOT set: User=/DynamicUser= and CapabilityBoundingSet= (the
  # restart path needs real root and is rarely exercised, so it is not worth
  # guessing at), PrivateUsers=, ProtectProc=/ProcSubset= (systemctl may read
  # /proc), PrivateNetwork= and IPAddressDeny= (the probe IS the network).
  systemd.services.tailscale-dns-watchdog.serviceConfig = {
    NoNewPrivileges = true; # no setuid helpers; root needs none to restart
    ProtectSystem = "strict"; # only the StateDirectory is written
    ProtectHome = true; # never touches /home, /root or /run/user
    PrivateTmp = true; # no temp files (command substitution uses pipes)
    PrivateDevices = true; # only /dev/null and /dev/urandom, both kept
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true; # PID 1 restarts tailscaled, not this unit
    ProtectClock = true;
    ProtectHostname = true; # hostname is interpolated at build time
    RestrictNamespaces = true;
    RestrictSUIDSGID = true;
    RestrictRealtime = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true; # bash/dig/curl/systemctl, no JIT
    SystemCallArchitectures = "native";
    SystemCallFilter = [ "@system-service" ];
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_INET"
      "AF_INET6"
      "AF_NETLINK"
    ];
    UMask = "0077"; # its state files are its own
  };

  # Swap space (4GB for Open-WebUI + builds on 8GB VPS)
  swapDevices = [
    {
      device = "/swapfile";
      size = 4096; # 4GB
    }
  ];

  networking.hostName = "sancta-choir";

  # No OpenSSH keys for root. Admin access is the named `alexandru` account on
  # the tailnet-only 2222 listener (hosts/sancta-choir/ssh-admin.nix); rescue
  # is the Hetzner console/rescue system.

  # Fresh install — NixOS 25.05
  system.stateVersion = "25.05";
}
