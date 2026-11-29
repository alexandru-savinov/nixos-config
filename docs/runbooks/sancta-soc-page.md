# Verify the SOC page GitHub calls on choir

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

The current fixture contains seven calls. If the diff changes, review the new
arguments and verify them against the wrapper before updating the fixture.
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
