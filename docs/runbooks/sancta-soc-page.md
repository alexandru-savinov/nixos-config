# Verify the SOC page GitHub calls on choir

The fine-grained read-only PAT is the GitHub write boundary. The credential
wrapper adds defense in depth by allowing only the generator's six REST
routes and their route-specific query keys. It forces GET for those calls.
For paginated reads and redirects, GitHub CLI follows the next links and
redirects in GitHub's own responses, with GET, after the wrapper validates
the initial URL. The wrapper does not re-check those hops. They come from
GitHub, not from the caller, and gh does not send the token to another host.
This residual is accepted: the read-only PAT bounds what any hop can do.

The sole GraphQL exception is
`gh pr view <positive decimal number> -R <owner>/<repo> --json state,isDraft,mergeStateStatus,mergedAt,statusCheckRollup`.
GitHub CLI sends a read-only query to `https://api.github.com/graphql` with
HTTP POST. Fetching `statusCheckRollup` may take further read-only GraphQL
POSTs within the same command. The PR number is limited to 9 digits, inside
GraphQL's Int range. The wrapper clears inherited debug and proxy settings before it
launches GitHub CLI.

From the NixOS configuration checkout on choir, use an account that can read
the mounted INDEX. Extract the live generator's GitHub arguments, compare them
with the fixture, and replay them through the checkout's wrapper. The extractor
parses JavaScript without executing it. The replay uses a fake `gh` and a
synthetic credential.

```bash
(
  set -e
  calls=$(mktemp)
  trap 'rm -f -- "$calls"' EXIT
  nix shell --impure --expr '
    let pkgs = (builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
    in pkgs.python3.withPackages (ps: [ ps.tree-sitter ps.tree-sitter-javascript ])
  ' --command python3 tests/sancta-soc-page-gh-calls.py \
    /var/lib/sancta/.claude/index/gallery/soc.mjs > "$calls"
  diff -u tests/fixtures/sancta-soc-page-gh-calls.jsonl "$calls"
  bash tests/sancta-soc-page-gh-arms.sh modules/services/sancta-soc-page-gh.sh \
    "$(command -v gh)" "$calls"
)
```

The fixture contains eight argument lists from seven call sites, including
one lookup for each distinct PR reference in the generator. The extractor
reads the repository and PR references from source and fails on unsupported
process invocation forms. If the diff changes, review the new arguments and
verify them against the wrapper before updating the fixture.
Only the extracted argv belongs in this repository. Keep `soc.mjs` in INDEX.

After activating the generation, run the oneshot to verify the installed
wrapper, GitHub credential, and publication gate together.

```bash
sudo systemctl start sancta-soc-page.service
systemctl show sancta-soc-page.service -p ExecMainStartTimestamp -p Result -p ExecMainStatus
sudo journalctl -u sancta-soc-page.service -n 30 --no-pager
```

Confirm the timestamp matches the new invocation and the unit reports
`Result=success` and `ExecMainStatus=0`.
