# n8n encryption key rotation

`N8N_ENCRYPTION_KEY` (wired via `services.n8n-tailscale.encryptionKeyFile`,
agenix secret `n8n-encryption-key.age`) encrypts every credential stored in
n8n's database. Rotating it is **destructive for stored credentials**: n8n
has no built-in re-encryption — anything encrypted with the old key becomes
unreadable after the swap.

## When to rotate

- Suspected key compromise (the agenix file leaked decrypted, a host with
  decryption access was compromised, the key appeared in logs/console).
- A host key that could decrypt `n8n-encryption-key.age` rotated under
  unclear circumstances (see `docs/SECRETS-ROTATION.md` for the agenix
  fail-open trap — verify the secret still decrypts to 64 hex chars first).
- No scheduled rotation otherwise: rotating without cause only risks
  credential loss, and the key never leaves the host (delivered via agenix
  to `/run/agenix`, held in n8n's process env).

## Procedure

This deployment is declarative-first: credentials that matter should be in
the `credentialsFile` overwrite (or re-enterable from the services they
belong to). Inventory first:

```bash
# 1. List stored credentials (on rpi5)
sudo sqlite3 /var/lib/n8n/.n8n/database.sqlite \
  "SELECT id, name, type FROM credentials_entity;"

# 2. For anything not re-creatable, export via UI (Credentials → ⋯ → Export)
#    or note the upstream source (bot tokens, API keys) for re-entry.
```

Then rotate:

```bash
# 3. Generate the new key
openssl rand -hex 32

# 4. On the editing host (one whose SSH host key matches the secret's
#    recipient stanza; see docs/SECRETS-ROTATION.md first), replace the
#    agenix secret in a new worktree branch based on fresh main, never in
#    the checkout you deploy from. Each command runs only if the one before
#    it succeeded:
B=fix/n8n-key-rotation-$(date -u +%Y%m%d%H%M) && W=~/nixos-config-${B##*/} \
  && cd ~/nixos-config && git fetch origin \
  && git worktree add "$W" -b "$B" origin/main && cd "$W" \
  && test "$(git branch --show-current)" = "$B" \
  && (cd secrets && agenix -e n8n-encryption-key.age)

# 5. Before merging: on the Pi, in the clean deploy checkout on current
#    main, run the Pi cache gate in docs/rpi5-switch-cache-check.md.
#    If it says STOP, do not merge; nothing has changed yet. Tell the owner
#    if the rotation is urgent.
#    If it passed, tell everyone who deploys the Pi (owner and agents) that
#    no other rpi5-full build or switch runs from main from the merge until
#    step 8 passes or the revert PR lands: any switch from main in that
#    window ships the new key without the wipe in step 7.
#    Then, on the editing host, commit the new secret, record its blob and
#    merge it through a PR:
cd "$W" && test "$(git branch --show-current)" = "$B" \
  && git commit -m "fix: rotate n8n encryption key" secrets/n8n-encryption-key.age \
  && git rev-parse HEAD:secrets/n8n-encryption-key.age \
  && git push -u origin "$B" && gh pr create --fill
#    Record the printed blob as KEY_BLOB. After the PR is merged, on the Pi,
#    sync the deploy checkout to exactly origin/main and check that it
#    carries that blob:
cd ~/nixos-config && git fetch origin && git switch main && git pull --ff-only \
  && test "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" \
  && test "$(git rev-parse HEAD:secrets/n8n-encryption-key.age)" = "$KEY_BLOB" \
  && test -z "$(git status --porcelain)" \
  && git rev-parse HEAD    # record this revision as GATED
#    If any check fails, stop: the checkout is not the merged rotation.

# 6. Before stopping anything: run the gate again in this checkout, on the
#    merged commit, and read the result.
#    If it says STOP: do not continue to step 7. n8n is still running with
#    its old key. Revert the secret PR through a PR; the hold on other
#    rpi5-full switches stays until the revert lands. If the key is
#    compromised, tell the owner instead of waiting.

# 7. In the same checkout, check that it is still the gated revision with
#    the new key, then stop n8n, wipe the now-undecryptable credentials,
#    deploy, restart. Nothing runs if a check fails:
cd ~/nixos-config && test -z "$(git status --porcelain)" \
  && test "$(git rev-parse HEAD)" = "$GATED" \
  && test "$(git rev-parse HEAD:secrets/n8n-encryption-key.age)" = "$KEY_BLOB" \
  && sudo systemctl stop n8n \
  && sudo sqlite3 /var/lib/n8n/.n8n/database.sqlite "DELETE FROM credentials_entity;" \
  && sudo nixos-rebuild switch --flake .#rpi5-full   # ships the new key

# 8. Verify n8n is healthy with the new key
systemctl status n8n
curl -sf http://127.0.0.1:5678/healthz && echo OK

# 9. Re-enter credentials (UI) or re-import the declarative credentialsFile
#    (restart triggers CREDENTIALS_OVERWRITE_DATA_FILE re-application).

# 10. Lift the hold on other rpi5-full switches. On the editing host,
#     remove the rotation worktree and branch:
cd ~/nixos-config && git worktree remove "$W" && git branch -D "$B"
```

## Notes

- **Do not** delete the whole database — workflows, executions and settings
  are not encrypted with this key; only `credentials_entity` is affected.
- n8n refuses to start cleanly if the key changes while old credentials
  exist (decryption errors at credential use, not at boot) — that is why
  step 7 deletes them explicitly rather than leaving zombie rows.
- The `~/.n8n/config` file inside the state dir caches an encryption key
  for setups without the env var; this deployment always sets
  `N8N_ENCRYPTION_KEY` from the env file, which takes precedence.
- Upstream reference: https://docs.n8n.io/hosting/configuration/environment-variables/deployment/
  (`N8N_ENCRYPTION_KEY`).
