{ pkgs ? import <nixpkgs> { }
, # Repo root — the n8n module reads ''${self}/scripts/generate-apkg.py.
  # The flake passes its real `self`; the default works for standalone runs.
  self ? ../.
,
}:

pkgs.testers.nixosTest {
  name = "n8n-declarative-test";

  nodes.machine = { config, pkgs, ... }: {
    imports = [ ../modules/services/n8n.nix ];

    # The server and workflow-import CLI run together. The default 1 GiB
    # guest exhausts memory during import and panics before assertions run.
    virtualisation.memorySize = 4096;

    # The n8n module takes `self` as a module argument (this nixpkgs'
    # makeTest has no node.specialArgs, so inject via _module.args).
    _module.args.self = self;

    # NOTE: n8n is unfree (Sustainable Use License). The pkgs instance passed
    # in must be created with config.allowUnfree = true (flake.nix nixpkgsFor
    # does this) — setting nixpkgs.config here would conflict with the
    # externally created instance the test framework injects.

    # Mock secrets (plaintext for testing)
    environment.etc."n8n-encryption-key".text = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    # Admin password: runs the setup's admin path (sqlite3 as n8n) on every start.
    environment.etc."n8n-admin-password".text = "test-admin-password-12345";

    environment.etc."n8n-credentials.json".text = builtins.toJSON {
      httpHeaderAuth = {
        name = "X-Test-Auth";
        value = "test-credential-value-12345";
      };
    };

    # Test workflow (minimal valid workflow - MUST have stable id!)
    # A workflow whose id would be interpolated into SQL: the diagnostic must refuse it.
    environment.etc."n8n-bad-id-workflow.json".text = builtins.toJSON {
      id = "x' OR '1'='1";
      name = "Bad id";
      nodes = [ ];
      connections = { };
    };

    environment.etc."n8n-test-workflow.json".text = builtins.toJSON {
      id = "test-declarative-import"; # REQUIRED for idempotency
      name = "Test Declarative Import";
      nodes = [
        {
          id = "start";
          name = "Start";
          type = "n8n-nodes-base.manualTrigger";
          typeVersion = 1;
          position = [ 250 300 ];
          parameters = { };
        }
      ];
      connections = { };
      active = false;
      settings = { };
    };

    services.n8n-tailscale = {
      enable = true;
      encryptionKeyFile = "/etc/n8n-encryption-key";
      credentialsFile = "/etc/n8n-credentials.json";
      adminPasswordFile = "/etc/n8n-admin-password";
      workflows = [ "/etc/n8n-test-workflow.json" ];
      # Turns on the .n8n/nodes setup in the root ExecStartPre (no installer runs without
      # adminPasswordFile): the fresh-state handoff under UMask 0077 is what this exercises.
      communityPackages = [ "n8n-nodes-placeholder" ];
      tailscaleServe.enable = false; # No tailscale in test VM
      # Enable public API for testing workflow verification
      extraEnvironment.N8N_PUBLIC_API_DISABLED = "false";
    };

    # sqlite3 for verifying workflow import
    environment.systemPackages = [ pkgs.sqlite pkgs.jq ];

    networking.firewall.allowedTCPPorts = [ 5678 ];
  };

  testScript = ''
    start_all()

    # Wait for n8n service to be active
    machine.wait_for_unit("n8n.service")
    machine.wait_for_open_port(5678)

    # Workflow import runs in the dedicated n8n-workflow-sync.service (not
    # n8n.service ExecStartPost as in earlier module versions). Wait for its
    # completion message instead of sleeping a fixed interval.
    print("Waiting for workflow import to complete...")
    machine.wait_until_succeeds(
        "journalctl -u n8n-workflow-sync.service | grep -q 'Workflow import complete'",
        timeout=300,
    )

    # The sync unit restarts n8n after import (webhook registration) —
    # re-await the service before poking at its process.
    machine.wait_for_unit("n8n.service")
    machine.wait_for_open_port(5678)

    # Get n8n process PID
    pid = machine.succeed("systemctl show --property MainPID --value n8n.service").strip()

    # 1. Verify credentials file env var is set
    print("Checking credentials env var...")
    machine.succeed(f"grep -z 'CREDENTIALS_OVERWRITE_DATA_FILE=/run/n8n-setup/credentials.json' /proc/{pid}/environ")

    # 2. Verify credentials file exists and is readable
    print("Checking credentials file...")
    machine.succeed("test -f /run/n8n-setup/credentials.json")
    machine.succeed("sudo -u n8n cat /run/n8n-setup/credentials.json | grep -q 'X-Test-Auth'")

    # 2b. The runtime env directory is root-owned: the service user can read the
    # credentials it needs but cannot write, replace or read the env file.
    print("Checking runtime env ownership...")
    def mode(p):
        return machine.succeed(f"stat -c '%a %U %G' {p}").strip()
    assert mode("/run/n8n-setup") == "750 root n8n", mode("/run/n8n-setup")
    assert mode("/run/n8n-setup/env") == "600 root root", mode("/run/n8n-setup/env")
    assert mode("/run/n8n-setup/credentials.json") == "640 root n8n", mode("/run/n8n-setup/credentials.json")
    machine.fail("sudo -u n8n touch /run/n8n-setup/x")
    machine.fail("sudo -u n8n mv /run/n8n-setup/env /run/n8n-setup/env.old")
    machine.fail("sudo -u n8n cat /run/n8n-setup/env")
    machine.succeed("test ! -e /run/n8n/env && test ! -e /run/n8n/credentials.json")

    # 3. Show import logs for debugging
    import_logs = machine.succeed("journalctl -u n8n-workflow-sync.service --no-pager | grep -E '(Import|import|workflow)' || echo 'No import logs found'")
    print(f"Import logs: {import_logs}")

    # 4. Verify n8n responds (basic health check). Use /healthz — the same
    # endpoint the module gates on; GET / can return a non-200 while the
    # app is still warming up after the post-import restart.
    print("Checking n8n health...")
    machine.wait_until_succeeds("curl -sf http://127.0.0.1:5678/healthz", timeout=120)

    # 5. CRITICAL: Verify workflow was ACTUALLY imported
    # The API requires authentication, so check via database or CLI export
    print("Verifying workflow exists in n8n database...")
    # Use sqlite3 to query the workflow table directly
    result = machine.succeed("sqlite3 /var/lib/n8n/.n8n/database.sqlite \"SELECT name FROM workflow_entity WHERE id='test-declarative-import' OR name='Test Declarative Import';\"")
    print(f"Database query result: {result}")
    assert "Test Declarative Import" in result, \
        f"Workflow not found in database! Query returned: {result}"

    # 6. The state directory is private to n8n on a fresh start, including what the root
    # setup creates under UMask 0077 (.n8n and .n8n/nodes, parent first) and the data dirs.
    print("Checking state directory modes...")
    def mode(p):
        return machine.succeed(f"stat -c '%a %U %G' {p}").strip()
    for p in ["/var/lib/n8n", "/var/lib/n8n/.n8n", "/var/lib/n8n/.n8n/nodes",
              "/var/lib/n8n/anki-decks", "/var/lib/n8n/jobs", "/var/lib/n8n/cache"]:
        assert mode(p) == "700 n8n n8n", f"{p}: {mode(p)}"
    machine.succeed("test ! -e /var/lib/n8n/.n8n/config || test \"$(stat -c '%a %U' /var/lib/n8n/.n8n/config)\" = '600 n8n'")
    machine.succeed("test -z \"$(find /var/lib/n8n -xdev -user root -print -quit)\"")

    # 7. The diagnostic runs only as n8n, from stdin, and refuses an id it would put into SQL.
    print("Checking n8n-diagnose-workflow...")
    out = machine.fail("n8n-diagnose-workflow test-declarative-import < /etc/n8n-test-workflow.json 2>&1")
    assert "sudo -u n8n n8n-diagnose-workflow test-declarative-import < n8n-workflows/test-declarative-import.json" in out, out
    out = machine.succeed("sudo -u n8n n8n-diagnose-workflow test-declarative-import < /etc/n8n-test-workflow.json 2>&1")
    assert "Workflow found in database" in out, out
    out = machine.fail("sudo -u n8n n8n-diagnose-workflow bad-id < /etc/n8n-bad-id-workflow.json 2>&1")
    assert "Invalid or missing workflow id" in out, out
    machine.fail("sudo -u n8n n8n-diagnose-workflow '../x' < /etc/n8n-test-workflow.json")

    # 8. The diagnostic works from a checkout the service user cannot read (stdin is
    # opened by the caller), makes no network request (no curl in its closure) and
    # writes nothing: with n8n stopped, the database files are unchanged after a run.
    print("Checking the diagnostic is read-only and offline...")
    machine.succeed("install -d -m 0700 /root/checkout && cp /etc/n8n-test-workflow.json /root/checkout/wf.json")
    machine.fail("sudo -u n8n test -r /root/checkout/wf.json")
    machine.succeed("! nix-store -qR \"$(readlink -f \"$(command -v n8n-diagnose-workflow)\")\" | grep -q -- '-curl-'")
    machine.succeed("systemctl stop n8n-workflow-sync.service n8n.service")
    before = machine.succeed("sha256sum /var/lib/n8n/.n8n/database.sqlite* | sort")
    out = machine.succeed("sudo -u n8n n8n-diagnose-workflow test-declarative-import < /root/checkout/wf.json 2>&1")
    assert "Workflow found in database" in out, out
    assert "settings" in out, out
    # An rc file in n8n's home (its state dir) is never read by the diagnostic's sqlite3.
    machine.succeed("sudo -u n8n sh -c 'printf \".print RCFILE-READ\\n\" > /var/lib/n8n/.sqliterc'")
    out = machine.succeed("sudo -u n8n n8n-diagnose-workflow test-declarative-import < /root/checkout/wf.json 2>&1")
    assert "RCFILE-READ" not in out, out
    machine.succeed("rm /var/lib/n8n/.sqliterc")
    after = machine.succeed("sha256sum /var/lib/n8n/.n8n/database.sqlite* | sort")
    assert before == after, f"database changed:\n{before}\n{after}"

    # 8b. A settings-only difference is reported, and every printed name is a JSON string.
    machine.succeed("""jq '.settings = {"timezone": "Pacific/Apia"} | .nodes[0].name = "Start\\nIDENTICAL: forged"' /root/checkout/wf.json > /root/checkout/wf-tz.json""")
    out = machine.succeed("sudo -u n8n n8n-diagnose-workflow test-declarative-import < /root/checkout/wf-tz.json 2>&1")
    assert "differs: settings" in out, out
    # The forged status sits inside a JSON string, escaped, never on its own line.
    assert "\nIDENTICAL: forged" not in out and "Start\\nIDENTICAL: forged" in out, out

    # 8c. The verdict is on the published version n8n runs, not on the editable draft:
    # a draft matching the source over a stale published version is reported DIFFERENT.
    sq = "sudo -u n8n sqlite3 -batch -init /dev/null /var/lib/n8n/.n8n/database.sqlite"
    print(machine.succeed(f"{sq} 'PRAGMA table_info(workflow_history);'"))
    machine.succeed(f"""{sq} "INSERT INTO workflow_history (versionId, workflowId, nodes, connections, authors, createdAt, updatedAt) VALUES ('vtest-stale', 'test-declarative-import', '[]', '{{}}', 'test', datetime('now'), datetime('now'));" """)
    machine.succeed(f"""{sq} "UPDATE workflow_entity SET activeVersionId='vtest-stale' WHERE id='test-declarative-import';" """)
    out = machine.succeed("sudo -u n8n n8n-diagnose-workflow test-declarative-import < /root/checkout/wf.json 2>&1")
    assert "Draft: same as the source" in out and "PUBLISHED VERSION IS DIFFERENT" in out, out
    machine.succeed(f"""{sq} "UPDATE workflow_history SET nodes=(SELECT nodes FROM workflow_entity WHERE id='test-declarative-import'), connections=(SELECT connections FROM workflow_entity WHERE id='test-declarative-import') WHERE versionId='vtest-stale';" """)
    out = machine.succeed("sudo -u n8n n8n-diagnose-workflow test-declarative-import < /root/checkout/wf.json 2>&1")
    assert "IDENTICAL: the published version n8n runs matches the source" in out, out
    machine.succeed(f"""{sq} "UPDATE workflow_entity SET activeVersionId=NULL WHERE id='test-declarative-import'; DELETE FROM workflow_history WHERE versionId='vtest-stale';" """)

    # 8d. No root unit loads the env file, and rc files in n8n's home are never read:
    # the setup's admin path (sqlite3 as n8n) runs on this restart with both planted.
    assert machine.succeed("systemctl show n8n-setup.service n8n-workflow-sync.service -p EnvironmentFiles --value").strip() == ""
    machine.succeed("sudo -u n8n sh -c 'mkdir -p /var/lib/n8n/.config/sqlite3 && echo .shell touch /var/lib/n8n/rc-ran > /var/lib/n8n/.config/sqlite3/sqliterc && cp /var/lib/n8n/.config/sqlite3/sqliterc /var/lib/n8n/.sqliterc'")
    machine.succeed("systemctl start n8n.service")
    machine.wait_for_unit("n8n.service")
    machine.succeed("test ! -e /var/lib/n8n/rc-ran")
    machine.succeed("rm -r /var/lib/n8n/.config/sqlite3 /var/lib/n8n/.sqliterc")
    machine.succeed("systemctl stop n8n.service")

    # 9. Upgrade from root-owned state: the setup hands it back to n8n and the
    # service starts (tmpfiles cannot: unsafe path transition under an n8n-owned dir).
    print("Checking upgrade from root-owned state...")
    machine.succeed("chown root:root /var/lib/n8n/.n8n/nodes /var/lib/n8n/jobs && chmod 0755 /var/lib/n8n/.n8n/nodes /var/lib/n8n/jobs")
    machine.succeed("chmod 0644 /var/lib/n8n/.n8n/config")
    machine.succeed("systemctl start n8n.service")
    machine.wait_for_unit("n8n.service")
    for p in ["/var/lib/n8n/.n8n/nodes", "/var/lib/n8n/jobs"]:
        assert mode(p) == "700 n8n n8n", f"{p}: {mode(p)}"
    assert machine.succeed("stat -c '%a %U' /var/lib/n8n/.n8n/config").strip() == "600 n8n"

    # 9b. A state-dir symlink pointing at the root-owned runtime dir is refused, and that
    # dir stays root:n8n 0750.
    print("Checking a symlink to the runtime dir is refused...")
    machine.succeed("systemctl stop n8n.service")
    machine.succeed("mv /var/lib/n8n/jobs /var/lib/n8n/jobs.real && ln -s /run/n8n-setup /var/lib/n8n/jobs && chown -h n8n:n8n /var/lib/n8n/jobs")
    machine.fail("systemctl start n8n.service")
    assert mode("/run/n8n-setup") == "750 root n8n", mode("/run/n8n-setup")
    machine.succeed("rm /var/lib/n8n/jobs && mv /var/lib/n8n/jobs.real /var/lib/n8n/jobs")

    # 10. A symlink planted in the state directory is refused, and its target is untouched.
    print("Checking a planted symlink is refused...")
    machine.succeed("systemctl stop n8n.service")
    machine.succeed("install -d -m 0755 -o root -g root /var/lib/outside")
    machine.succeed("mv /var/lib/n8n/.n8n /var/lib/n8n/.n8n.real && ln -s /var/lib/outside /var/lib/n8n/.n8n && chown -h n8n:n8n /var/lib/n8n/.n8n")
    machine.fail("systemctl start n8n.service")
    assert mode("/var/lib/outside") == "755 root root", mode("/var/lib/outside")
    machine.succeed("test -z \"$(ls -A /var/lib/outside)\"")
    machine.succeed("rm /var/lib/n8n/.n8n && mv /var/lib/n8n/.n8n.real /var/lib/n8n/.n8n")

    print("All n8n declarative tests passed!")
  '';
}
