# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

**rpi5 host rule:** On the rpi5 host itself, agents run evaluations and dry runs only. No `nix build`, `nix flake check`, `nix-store --realise`, image builds, `nix fmt` or other checkout writes, and no `nixos-rebuild` of any kind. Every build or switch of an rpi5 target is the owner's, per the Owner override in docs/rpi5-switch-cache-check.md. This rule overrides any recipe in this file or in the repository's docs.

**Pi cache gate:** every Pi build or switch line anywhere in this repo is subject to this gate; none is a standalone instruction. See `docs/rpi5-switch-cache-check.md`.

## Current Environment

**You are running on rpi5** (Raspberry Pi 5, aarch64-linux). The **primary deploy target** is `rpi5-full`. The `sancta-choir` VPS is the always-on agent host (Sancta worker + herdr).

| Task | Command | Notes |
|------|---------|-------|
| Cache gate (first) | see `docs/rpi5-switch-cache-check.md` | **Before any build or switch of `rpi5-full`**: dry run on the Pi, read the list, stop on any kernel/firmware build. On the Pi the dry run runs as `nixos` (`sudo nix build` fails on the checkout) and prints the two TTL warnings: an agent then stops and gathers evidence by dry runs and reads only, never a build; only the owner switches, by the "Owner override" in that runbook, not by the "Build for deploy" and "Deploy locally" rows below |
| Build & validate | `nix flake check` | Evaluates all configs |
| Build for deploy | owner only, as step 3 of that override | Agents do not build the Pi system while the two TTL warnings are printed. **Always use `rpi5-full`**, not `rpi5` |
| Deploy locally | owner only: the "Owner override" in `docs/rpi5-switch-cache-check.md` | Agents do not switch the Pi; no `sudo nixos-rebuild switch` |
| SD image (rare) | `nix build .#images.rpi5-sd-image` | Uses minimal `rpi5` config |

### Default Deploy Target

**When the user says "deploy", "build", or "rebuild" without specifying a target, ALWAYS use `rpi5-full`.**

The `sancta-choir` configuration (x86_64 Hetzner VPS) hosts the **Sancta worker + herdr** (always-on agent host). It is built in CI but deployed separately. Only build or deploy `sancta-choir` when the user explicitly asks for it by name.

> **⚠️ Remote VPS deploys are NOT atomic.** On the GRUB-based Hetzner host `sancta-choir`, `nixos-rebuild switch` builds → updates GRUB → activates; an OOM-killed build on a small-RAM box can leave an unbootable system (the ~10h #252 outage). For any remote VPS deploy: gate the switch on a successful build **and throttle it** — `nixos-rebuild build --flake .#<host> --max-jobs 1 --cores 1 && nixos-rebuild switch …` — and prefer `nixos-rebuild boot` (or `system.autoUpgrade.operation = "boot"`) for risky changes, so a bad generation only needs a reboot. `scripts/deploy.sh` and `scripts/install.sh` already apply the `--max-jobs 1 --cores 1` throttle; `sancta-choir` carries a swapfile. `sancta-choir` runs 26.11 since 2026-12-20. **A switch from a 25.11 generation (after a rollback) is never used, with or without the scripts:** the 25.11 → 26.11 step is a planned boot transition with console access, per `docs/sancta-choir-2611-boot-transition.md`. The three scripts refuse it; a plain `nixos-rebuild switch` does not, so check `readlink -f /run/current-system` first. (`sancta-claw` and `hermes-claw` were the other two Hetzner VPS hosts this warning covered; both retired 2026-08-20 — see docs/retired.md.)

**Tailscale hostname:**
- `rpi5` or `rpi5.tail4249a9.ts.net`

## Project Overview

Flake-based NixOS configuration:
- **rpi5-full** (aarch64-linux): Raspberry Pi 5 ← **You are here** (only active host)
- **rpi5** (aarch64-linux): Minimal config for SD image builds only
- **sancta-choir** (x86_64-linux): Hetzner VPS — Sancta worker + herdr, always-on agent host

Retired 2026-08-20 (destroyed, not coming back — see `docs/retired.md`): `sancta-claw` (dedicated OpenClaw host), `hermes-claw` (dedicated Hermes Agent host), `zero-kuzea` (dedicated NullClaw host).

## Commands

```bash
# Cache gate: before ANY build or switch of rpi5-full, run the dry run in
# docs/rpi5-switch-cache-check.md on the Pi and read the result. Stop on any
# kernel, firmware or device-tree build, any error, any unexpected local
# build, or any warning not allowed by the runbook's exact warning rule.

# Validate (may build; never on the Pi, see the rpi5 host rule)
nix flake check
nix fmt

# rpi5: agents run dry runs and reads only; builds and switches are the
# owner's, per the Owner override in docs/rpi5-switch-cache-check.md.

# Tests
nix-shell --run "pytest tests/ -v"

# Secrets
cd secrets && agenix -e <secret>.age    # Edit secret
cd secrets && agenix -r                  # Re-encrypt all

# RPi5 SD image (rare, for fresh installs only)
nix build .#images.rpi5-sd-image
```

## Architecture

```
hosts/common.nix                 # Shared: SSH, zram, flakes
hosts/<hostname>/configuration.nix
modules/services/                # Custom service wrappers
modules/system/                  # Networking, packages
secrets/                         # Agenix .age files
```

### Where to Put Things

| What | Where |
|------|-------|
| New service module | `modules/services/<name>.nix` |
| System-wide packages | `modules/system/packages.nix` |
| Host-specific config | `hosts/<hostname>/configuration.nix` |
| Shared across all hosts | `hosts/common.nix` |
| New secret | `secrets/<name>.age` + `secrets/secrets.nix` |
| Flake input | `flake.nix` inputs section |

## Services

Custom NixOS modules wrap upstream services with Tailscale integration and agenix secrets:

| Module | Port | Description |
|--------|------|-------------|
| `services.open-webui-tailscale` | 8080 | AI gateway (OpenRouter + Tavily Search) |
| `services.n8n-tailscale` | 5678 | Workflow automation with execution pruning |
| `services.nixframe` | VT 7 / HDMI | Digital photo frame with n8n upload |
| `services.gatus-tailscale` | 3001 | Declarative status monitoring |
| `services.qdrant-tailscale` | 6333 | Vector database for RAG on ARM |
| `services.tailscale` | - | Mesh VPN (all services exposed via Tailscale only) |
| `services.sancta-gallery` (sancta-choir) | 8739 | Rendered surface, publish-gated. Binds the tailnet address directly — documented exception below |

**Security Pattern:** Services bind to `127.0.0.1` only, accessed via Tailscale Serve HTTPS proxy. Localhost binding provides defense-in-depth. (`modules/services/openclaw.nix`, which used a different model — file-based inbox with per-UID nftables network restriction, no listener — was deleted 2026-08-22; see `docs/retired.md`.)

**Documented exception — `sancta-gallery` on `sancta-choir`.** It binds its tailnet address directly instead of loopback + Serve. A page mounted as a *path* under Serve's `/ → 127.0.0.1:8080` catch-all failed silently and the URL returned 200 with the proxied app's own page: longest-prefix routing makes `/` the parent of every path, and an SPA history-fallback answers 200 to anything, so composed they form a total function over the URL space in which no mistake is representable. Binding its own origin makes a dead service fail as `ECONNREFUSED`, which cannot be mistaken for content. Traffic stays inside WireGuard either way; `IPAddressAllow` is narrowed to Tailscale's CGNAT/ULA ranges and a non-Tailscale bind is rejected by assertion. **New services should still follow the loopback + Serve norm** — this exception is for a surface whose whole job is that a wrong URL must be visibly wrong.

Vigil's network design uses the same direct-bind exception for `vigil-tick`: its socket binds the configured Tailscale address on port 8747, with the Tailscale-only IP address filter on the socket unit. An absent socket listener fails as `ECONNREFUSED`; a failed socket-activated handler can instead reset the connection or time out. Bounded HTTP and freshness checks expose these failures rather than accepting an unrelated 200 from Serve's catch-all. The runtime/rpi5 wiring merged in PR #595; choir row-only wiring is in PR #596, which incorporates the updated main branch. Deployment and live socket acceptance on both hosts remain owner steps; verify their status using `docs/plans/2026-09-20-vigil-handoff.md` before relying on either endpoint.

Access URLs (HTTPS via Tailscale Serve):
- Open-WebUI: `https://rpi5.tail4249a9.ts.net`
- n8n: `https://rpi5.tail4249a9.ts.net:5678`
- NixFrame upload: `https://rpi5.tail4249a9.ts.net:5678/webhook/nixframe-ui`
- Gatus: `https://rpi5.tail4249a9.ts.net:3001`
- Qdrant: `https://rpi5.tail4249a9.ts.net:6333`

## Secrets (Agenix)

```nix
# Define in secrets/secrets.nix, then in host config:
age.secrets.my-secret.file = "${self}/secrets/my-secret.age";

# Use in service:
someService.secretFile = config.age.secrets.my-secret.path;
```

Current secrets: `openrouter-api-key`, `openai-api-key`, `tavily-api-key`, `n8n-encryption-key`, `n8n-admin-password`, `n8n-api-key`, `tailscale-auth-key`, `open-webui-secret-key`, `e2e-test-api-key`, `unifi-password`, `caldav-credentials`, `kuzea-caldav-credentials`, `kuzea-todoist-credentials`, `kuzea-airtable-credentials`, `hermes-env`

## CI/CD

GitHub Actions on push/PR: `nix flake check`, build sancta-choir (x86_64), evaluate rpi5 + rpi5-full (aarch64), format check. Main branch protected - use PRs.

## Git Workflow

**IMPORTANT:** Always use git worktrees when making code changes. Never commit directly to main.

### Worktree Discipline

**Before editing files or running any git operation** (commit, branch switch, cherry-pick), verify you are in the right place:

```bash
pwd                  # confirm directory
git branch --show-current  # confirm branch
```

Never commit one feature's changes into another feature's worktree.

### Pre-Switch Validation

**Before creating or switching to a worktree**, validate the current work:

```bash
# 1. Format check
nix fmt

# 2. Flake validation + tests
nix flake check

# 3. Cache gate: run the dry run in docs/rpi5-switch-cache-check.md on the
#    Pi and read the result. Stop here if it says STOP.
#    Skip steps 3 and 4 if `git status --porcelain` prints anything: the
#    gate runs only on a clean, committed tree.

# 4. rpi5: agents run dry runs and reads only; builds and switches are the
#    owner's, per the Owner override in docs/rpi5-switch-cache-check.md.
```

This ensures broken code isn't left behind when context-switching. On a
dirty tree, steps 1 and 2 still run; the Pi build waits until the work is
committed and the gate has passed on that commit.

### Worktree Commands

```bash
# Create worktree for new feature/fix
git worktree add ../nixos-config-<branch-name> -b <branch-name>
cd ../nixos-config-<branch-name>

# After PR is merged, clean up
git worktree remove ../nixos-config-<branch-name>
```

### Branch Naming
- `feat/<name>` - New features
- `fix/<name>` - Bug fixes
- `docs/<name>` - Documentation changes
- `refactor/<name>` - Code refactoring
- `chore/<name>` - Lock bumps and maintenance

### Security-Fix Closure Guard

**Before closing any `security` / `priority:critical` issue, prove the fix shipped — not merely that a PR or branch existed.** A fix on an unmerged branch (PR closed, `mergedAt = null`) leaves the vuln deployed and the issue falsely "handled" (the claude-yolo double-removal, #458: `84fb666` was never an ancestor of `main`, so the weak-password user stayed live until `75cba9c`/#368). This guard matters most for **manual closes** and issues triaged CLOSE without a merge — the auto-fix path already guarantees ancestry via merge + `git pull`.

Require the fix commit to be an ancestor of the deployed branch:

```bash
# Verdict + correct exit code; refuses to pass on unknown/unmerged commits.
scripts/verify-fix-shipped.sh <fix-commit>          # defaults to origin/main
# raw equivalent:
git fetch origin main
git merge-base --is-ancestor <fix-commit> origin/main && echo SHIPPED || echo NOT-SHIPPED
```

Close the issue only when this prints `SHIPPED` (exit 0). For auto-deploy hosts, also confirm the running generation includes it (`nixos-rebuild list-generations` / the deployed flake rev) before declaring it resolved.

## Claude Code

User-level CC config (skills, agents, slash commands, settings.json) comes
from the [claude-shared](https://github.com/alexandru-savinov/claude-shared)
flake. This repo only:

1. Imports the shared module via `modules/services/claude-shared.nix`
   (exposes `customModules.claudeShared.{enable,users}`).
2. Wires it into hosts that should get the full CC stack. Currently:
   `rpi5` / `rpi5-full` (full, via `rpi5-full` importing `rpi5`'s config) and
   `sancta-choir` (migrated from the legacy `customModules.claude` in #469).
3. Carries **project-level** skills under `.claude/skills/` — see below.

### Where to edit Claude Code content

**Not in this repo.** Edit in `~/.claude-shared/` — that is the canonical
local clone of the claude-shared flake on each machine. Symlinks
`~/.claude/{skills,agents,commands}` point into it, so edits to existing
files are visible to CC immediately.

```sh
cd ~/.claude-shared
$EDITOR content/skills/<name>/SKILL.md
git add . && git commit -m "..." && git push

# pick up on other hosts:
ssh nixos@<host> 'cd ~/.claude-shared && git pull'   # content edits — no rebuild
# OR — when you ADD/REMOVE a file or change module/default.nix, in three
# separate steps:
# 1. In a new nixos-config worktree branch based on fresh main (never on
#    main), update the lock, commit it and open a PR. Each command runs
#    only if the one before it succeeded:
B=chore/bump-claude-shared-$(date -u +%Y%m%d%H%M) && W=~/nixos-config-${B##*/} \
  && cd ~/nixos-config && git fetch origin \
  && git worktree add "$W" -b "$B" origin/main && cd "$W" \
  && test "$(git branch --show-current)" = "$B" \
  && nix flake update claude-shared && git commit -m "chore: bump claude-shared" flake.lock \
  && git push -u origin "$B" && gh pr create --fill
#    after the merge: cd ~/nixos-config && git worktree remove "$W" && git branch -D "$B"
# 2. On the Pi, sync to exactly the merged origin/main; the tree must be
#    clean. Record the revision for the gate:
cd ~/nixos-config && git fetch origin && git switch main && git pull --ff-only \
  && H=$(git rev-parse HEAD) && test -n "$H" && test "$H" = "$(git rev-parse origin/main)" \
  && S=$(git status --porcelain) && test -z "$S" && echo "$H"
# 3. Run the cache gate's dry run in docs/rpi5-switch-cache-check.md and
#    read the result; stop here if it says STOP.
# 4. rpi5: agents run dry runs and reads only; builds and switches are the
#    owner's, per the Owner override in docs/rpi5-switch-cache-check.md.
```

See `~/.claude-shared/README.md` for the full rebuild matrix.

### Slash Commands

Installed user-level via claude-shared:

| Command | When to Use |
|---------|-------------|
| `/commit` | Commit changes (runs `nix fmt` first) |
| `/commit-push-pr` | Commit, push, and create PR (runs `nix fmt` first) |
| `/local-review` | Pre-commit code review |
| `/screenshot` | Capture NixFrame display screenshot (args: `forecast`, `sidebar`, or empty for full) |
| `/clean_gone` | After merging PRs to clean up stale local branches |
| `/review-pr` | Before creating pull requests to catch issues early |
| `/feature-dev` | For complex feature implementations requiring architecture planning |

### Project-Level Skills

Skills tied to this repo (paths and conventions assume nixos-config) live
under `.claude/skills/` and are auto-discovered when CC's CWD is inside
the repo:

| Skill | Location | Purpose |
|-------|----------|---------|
| `review-fix-loop` | `.claude/skills/review-fix-loop/` | Autonomous review + fix + CI poll loop, scoped to this repo's conventions (nix flake check, known pre-existing CI failures) |
| `sweep-bugs` | `.claude/skills/sweep-bugs/` | Triage and fix multiple bugs in sequence with `/verify-first` + `/review-fix-loop` |

**Important:** `/commit` and `/commit-push-pr` both run `nix fmt` before
committing — use them instead of plain `git commit` to avoid CI
formatting failures.

## Verify Before Fixing

**Before applying any fix, follow this protocol — no exceptions:**

1. **State the hypothesis** — one sentence: *"I believe the root cause is X because Y."* Name the exact option, file, or behavior.
2. **Design a minimal test** — the smallest command that confirms or refutes the hypothesis *without making changes*:
   ```bash
   out=$(mktemp) && rc=0 && nix build --dry-run --no-update-lock-file --option allow-import-from-derivation false \
     .#nixosConfigurations.rpi5-full.config.system.build.toplevel > "$out" 2>&1 || rc=$?; echo "exit $rc, output in $out"  # capture current state; read the whole file
   nix eval .#nixosConfigurations.rpi5-full.config.<option>                   # inspect value
   grep -r "optionName" modules/                                              # find where it's set
   ```
3. **Run the test** — if it refutes the hypothesis, revise and repeat from step 1. Do NOT apply the fix anyway.
4. **Apply the fix** — minimal change only, exactly what the hypothesis identified.
5. **Verify** — re-run the same test. Confirm the problem is gone and no new warnings appeared.

**Anti-patterns to avoid:**
- Applying a fix that "seems right" without testing first
- Fixing multiple things at once (can't tell what caused what)
- Using `2>/dev/null` to suppress errors without understanding them

See also: `~/.claude/skills/verify-first/SKILL.md` (installed user-level via the claude-shared flake).

## Nix Code Style

- Use `lib.mkIf` for conditional options, not inline `if`
- Prefer `lib.mkDefault` for overridable defaults
- Module options: use `lib.mkEnableOption` for boolean enables
- Imports: group by type (modules, services, system)
- Secrets: always use `age.secrets.<name>.path`, never hardcode paths

## NixOS Module Patterns

Known pitfalls — do not repeat these:

- **Imports must be top-level** — never place `imports = [ ... ]` inside a `lib.mkIf` block; `imports` is evaluated before conditional logic by the NixOS module system, so conditional imports cause a module system type error at evaluation time
- **`stateVersion` conflicts** — bare assignments in host configs normally override `common.nix`, but upstream modules (e.g. `nixos-raspberrypi`) may set `system.stateVersion` at a higher priority; use `lib.mkForce` in the host config to override those
- **`useGlobalPkgs = true` does NOT suppress Home Manager version mismatch warnings** — it changes package scope, not version pinning; if `nixos-raspberrypi` diverges from the flake's nixpkgs version, suppress with `sharedModules = [ { home.enableNixpkgsReleaseCheck = false; } ]` (currently aligned at 25.11, so no suppression needed)
- **Always run `nix fmt` before committing** — CI runs `nix fmt -- --check .` and will fail if files are not formatted; use `/commit` to handle this automatically

## Adding New Services

1. Create module in `modules/services/<name>.nix`
2. Follow the Tailscale wrapper pattern:
   - Bind to `127.0.0.1` only
   - Create `<name>-tailscale-serve.service` for HTTPS proxy
   - Use `age.secrets` for sensitive config
3. Add to host configuration
4. Add secret to `secrets/secrets.nix` if needed

## n8n Async Workflow Pattern

For long-running n8n workflows (>60s), use the async job pattern to prevent browser timeout:

### Architecture
```
User → Main Webhook → Create Job ID → Trigger Worker → Return HTTP 202 immediately
                         │
                         ↓ (fire-and-forget)
                   Background Worker → Process → Update Status File

UI Polling → Status Endpoint → Read Status File → Return Progress JSON
```

### Key Components

| Component | Response Mode | Purpose |
|-----------|--------------|---------|
| Main webhook | `responseNode` | Create job, return 202 with statusUrl |
| Worker webhook | `onReceived` | Process in background |
| Status endpoint | `responseNode` | Read job status file |

### Fire-and-Forget Pattern
To trigger background work without blocking:
```json
{
  "options": { "timeout": 1000 },
  "continueOnFail": true
}
```

### Required Environment
Enable Node.js built-in modules for file-based status tracking:
```nix
extraEnvironment = {
  NODE_FUNCTION_ALLOW_BUILTIN = "fs,path,crypto";
};
```

### Job Storage
- Status files: `/var/lib/n8n/jobs/{jobId}/status.json`
- Image files: `/var/lib/n8n/jobs/{jobId}/img_{index}.bin`
- Audio files: `/var/lib/n8n/jobs/{jobId}/audio_{index}.bin`
- Auto-cleanup: `n8n-cleanup-jobs.timer` removes jobs older than 7 days
- Cache directory: `/var/lib/n8n/cache/{hash}.bin` (binary) + `{hash}.meta` (JSON metadata)
- Cache keys: `SHA256("img-v1:" + word + ":" + description)` for images, `SHA256("tts-v1:" + word)` for audio
- Cache TTL: 30 days via `n8n-cleanup-cache.timer`
- Cache invalidation: bump version prefix (e.g., `img-v1` → `img-v2`) when prompt template or TTS model changes; old files expire naturally

### Disk Offload for Large Binary Data
On memory-constrained hosts (RPi5, 4GB RAM), n8n loop iterations accumulate item data in memory. For workflows processing large binary blobs (images, audio) across many items:

1. **Write to disk early** — In Extract nodes, write raw bytes to `{jobDir}/` and return only the file path
2. **Pass paths, not data** — Loop items carry `imageFile`/`audioFile` paths instead of base64 strings
3. **Stream output to disk, never re-materialize** — The final assembly node (e.g., Prepare APKG Input) must **stream** its output: open the target file once (`fs.openSync`), then for each item read its binary from disk, `fs.writeSync` it into the output, and immediately null the per-item base64 vars before the next iteration. Return only the output file path — never build one in-memory object that holds every item's bytes at once.

⚠️ Do NOT "read all files back into memory just before output" — that re-materializes the entire payload and OOM'd the host again after PR #438. The streaming fix is `e098d06`; the task-runner heap bump in that commit was added headroom, not the mechanism — the real fix is never holding the full payload in memory.

This prevents OOM when processing 40+ items with ~200KB each of image + audio data.

**Caching layer**: Generated images and audio are cached in `/var/lib/n8n/cache/` using SHA256 keys with version prefixes (`img-v1:`, `tts-v1:`). Cache check nodes run before API calls; on hit, the cached binary is copied to the job directory and the API call is skipped entirely. To invalidate after prompt/model changes, bump the version prefix in both the Check and Extract Code nodes.

See PR #154 for reference implementation (`image-to-anki-*.json` workflows).

## Troubleshooting

### Build Failures

```bash
# Clear evaluation cache
rm -rf ~/.cache/nix/eval-cache*

# Check specific host (fast, catches config errors without building)
nix eval .#nixosConfigurations.rpi5-full.config.system.build.toplevel
```

### Service Issues

```bash
# Check service status (local on rpi5)
systemctl status <service>

# View logs
journalctl -u <service> -f
```

### Tailscale Issues

```bash
tailscale status
tailscale serve status
```

## Profiling & Debugging

### Installed Tools

| Tool | Package | Purpose |
|------|---------|---------|
| `strace` | `strace` | Syscall tracer for debugging service issues |
| `nix-tree` | `nix-tree` | Interactive closure size browser |

### Nix Evaluation Profiling

Profile where eval time is spent (built into Nix 2.31+, no extra tools needed):

```bash
# Generate collapsed stack trace
nix eval --eval-profiler flamegraph --eval-profile-file /tmp/eval.folded \
  .#nixosConfigurations.rpi5-full.config.system.build.toplevel

# Visualize: upload /tmp/eval.folded to https://speedscope.app
# Or generate SVG:
nix shell nixpkgs#flamegraph -c flamegraph.pl /tmp/eval.folded > /tmp/eval.svg
```

**Note:** Sampling-based - trivial expressions produce empty output. Flake eval is complex enough to work.

### On-Demand Tools (not installed, use via nix shell)

```bash
nix shell nixpkgs#flamegraph          # Flamegraph visualization
nix shell nixpkgs#nix-output-monitor  # Pretty build output (nom)
nix shell nixpkgs#nvd                 # Diff NixOS generations
nix shell github:Kha/nixprof          # Deeper Nix eval tracing
nix shell nixpkgs#statix              # Nix linter
nix shell nixpkgs#deadnix             # Find unused Nix code
```

### RPi5 Memory & Resource Monitoring

```bash
systemd-cgtop                    # Per-service CPU/memory/IO (requires reboot for memory after PR #202)
cat /proc/pressure/memory        # PSI memory pressure (requires reboot for psi=1)
systemctl status earlyoom        # OOM killer status
journalctl -u earlyoom -f        # Watch earlyoom decisions
```

**Important:** `cgroup_enable=memory` and `psi=1` boot params were added in PR #202 but require a **reboot** to take effect. Verify: `grep -q "cgroup_enable=memory" /proc/cmdline && echo "Applied" || echo "Reboot required"`. Until then, `systemd-cgtop` won't show memory columns and `/proc/pressure/` won't exist.

### perf (NOT available)

`linuxPackages.perf` has a kernel version mismatch (perf 6.18.2 vs running kernel 6.12.34). Do not add until the nixos-raspberrypi module updates.

## Service Configuration Notes

### Localhost Binding

Each service has its own environment variable for binding:

| Service | Variable | Value |
|---------|----------|-------|
| Open-WebUI | `host` option | `127.0.0.1` (default) |
| n8n | `N8N_LISTEN_ADDRESS` env | `127.0.0.1` |
| Gatus | `address` setting | `127.0.0.1` |
| Qdrant | `host` option | `127.0.0.1` (default) |

**Note:** n8n uses `N8N_LISTEN_ADDRESS`, not `N8N_HOST`. Always check official docs for correct variable names.

### Tailscale Serve Best Practices

1. **Port-specific cleanup:** Use `tailscale serve --https PORT off` in preStop, not `tailscale serve reset` (which breaks other services)

2. **Service ordering:** Tailscale Serve systemd services use `after` + `requires` on the main service, but this only waits for service start, not for the port to be listening

3. **Idempotent setup:** Check if serve is already configured before adding:
   ```bash
   if ! tailscale serve status | grep -q "https:PORT"; then
     tailscale serve --bg --https PORT http://127.0.0.1:PORT
   fi
   ```
