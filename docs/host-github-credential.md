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
`browse`. It also refuses explicit non-`github.com` hosts and URLs in command
arguments, and Git clone flags that override the program, template, or config.
For `api`, use a relative endpoint with `--include`, `--silent`, `--method`,
`--raw-field`, or `--input -` as needed. Send JSON on stdin for typed values
and filter output separately.

GitHub CLI holds the PAT in `GH_TOKEN` while it runs. It can spawn Git with
that environment, and Git can use account and repository configuration,
including configured helpers and hooks. A process with permission to inspect
the environment or read the account-owned agenix file can obtain the PAT. The
Git helper returns the PAT to Git for a successful HTTPS lookup for GitHub.com.

The Home Manager Git include resets earlier GitHub.com credential helpers.
Later configuration such as `~/.gitconfig` and repository-local config can
add helpers, including helpers that receive the PAT on `store`. Audit the
effective configuration before cutover and after changing either file. For
example, `git config --show-origin --get-regexp '^credential(\..*)?\.helper$'`
lists the helper entries and their origins from the target account's checkout.
The managed helper answers `store` and `erase` locally. On a failed `get`, it
returns `quit=true` and exits nonzero so Git stops credential lookup.
