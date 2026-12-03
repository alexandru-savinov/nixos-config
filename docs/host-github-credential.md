# Managed host GitHub credential

When enabled, the module installs a managed `gh` in the configured account's
Home Manager profile. The module exposes `services.host-github-credential.launcherPath`
as the stable path `/etc/host-github-credential/<user>/gh`. The I-22 probe and
unattended timers must call that path explicitly as the configured account.
Use `/etc/host-github-credential/sancta/gh` on choir and
`/etc/host-github-credential/nixos/gh` on rpi5-full. For example, the probe can
run `sudo -n -u sancta -- /etc/host-github-credential/sancta/gh api -i user`.
Other accounts, including the I-22 root control, continue to use their own
`gh`. Both hosts ship with the module disabled.

The compiled launcher checks the UID, sets `HOME` from the account's passwd
entry, and keeps the working directory so `gh` can find the current checkout.
It carries through `TERM`, `COLORTERM`, `NO_COLOR`, and `LANG`. It pins
`GH_HOST` to `github.com`, sets `PATH` to store-provided Git and coreutils,
and points `GH_CONFIG_DIR` and `XDG_DATA_HOME` at a read-only store directory.
It disables prompts, sets both pager variables to `cat`, and sets the editor
and browser variables to a store command that exits 1.

The managed entry point supports ordinary commands such as `pr`, `issue`,
`repo`, `run`, `workflow view/list`, `release view`, and `search`.
It refuses `auth` except masked `auth status` and the Git credential protocol,
`extension` (including `extensions` and `ext`), `alias`, `config set`,
`codespace` (including `cs`), `gpg-key`, `ssh-key`, `secret`, `variable`, and
`browse`. Dynamic shell completion is disabled for the managed entry point.
It validates repository selectors with go-gh v2.13.0, refuses whitespace in
selectors, and restricts explicit destination hosts to `github.com`. Host
checks cover repository and hostname options,
positional repository and URL selectors, and API endpoints. Text such as PR
titles, bodies, and comments can include links to other sites.
The launcher refuses `repo fork --clone`, which would forward clone options
to Git, and Git clone flags that override the program, template, or config.
For `api`, use a relative endpoint with `--include`, `--silent`, `--method`,
`--raw-field`, or `--input -` as needed. Send JSON on stdin for typed values
and filter output separately.

## Why the module rebuilds GitHub CLI

The module patches `gh` to add a validation mode that the launcher invokes
before handing the PAT to `gh`. Building the validator into the CLI lets it use
the same parser and command flag definitions as the binary that receives the
PAT. Each host that enables the module builds `gh` from source because the
patched derivation has no hit in the stock Nixpkgs binary cache.

If the patch stops applying after a Nixpkgs `gh` version bump, the host build
fails and blocks the Nixpkgs update until the patch is rebased. If the patch
requires a non-trivial rebase twice, replace it with a wrapper that accepts
repository selectors only in the canonical forms `OWNER/REPO` and
`https://github.com/...`.

## Credential boundaries

The agenix PAT file is owned by the configured account and has mode `0400`.
Any process running as that account can read the token directly. The launcher
routes the account's `gh` and Git credential operations through one managed
path that fails closed on invalid host selectors and refuses callers running
as a different UID. Under the audited configuration, the PAT stays out of
other credential helpers, the Nix store, unit environments, and logs.

The launcher leaves an agent running as that account with direct access to
the PAT even when untrusted pull request, issue, or shared content steers the
agent's actions. The controls for that scenario are the PAT's repository
scope, its 30-day expiry, and branch protection on `main`.

GitHub CLI holds the PAT in `GH_TOKEN` while it runs. A process with permission
to inspect that environment can obtain the PAT. Commands under `pr`, `issue`,
and `repo` keep their `--jq` and `--template` output options. The pinned jq
evaluator can expose the PAT to the calling account on stdout through
`--jq`. The pinned CLI can also print it through
`config get -h github.com oauth_token`. The launcher continues to
refuse `auth token` and `auth status -t`. GitHub CLI can spawn Git with the
token in its environment, and Git can use account and repository
configuration, including configured helpers and hooks. The managed Git helper
returns the PAT to Git for a successful HTTPS lookup for GitHub.com.

For some authenticated Git operations, `gh` registers its own executable as a
credential helper. That helper bypasses the launcher's HTTPS `github.com`
check. Global or repository-local Git config controlled by the account can
redirect a request through a `url.*.insteadOf` rewrite or a configured push URL.
If the internal helper supplies the PAT for the resulting host, Git can send
it there. The same account can already read the `0400` PAT file. GitHub CLI
also uses its internal helper for gist clones at `gist.github.com`, a GitHub
host.

The Home Manager Git include resets earlier GitHub.com credential helpers.
Later configuration such as `~/.gitconfig` and repository-local config can
add helpers, including helpers that receive the PAT on `store`. Audit the
effective configuration before cutover and after changing either file. For
example, `git config --show-origin --get-regexp '^credential(\..*)?\.helper$'`
lists the helper entries and their origins from the target account's checkout.
The managed helper answers `store` and `erase` locally. On a failed `get`, it
returns `quit=true` and exits nonzero so Git stops credential lookup.
