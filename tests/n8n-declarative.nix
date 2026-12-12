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

    # The fixture's placeholder community package must not reach the real installer
    # (it needs the network and a real package); the test asserts it is absent.
    systemd.services.n8n-community-packages.enable = pkgs.lib.mkForce false;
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

    # 0. On this fresh install the admin user exists: n8n-admin claimed the owner
    # placeholder after n8n created its database. The community installer is absent.
    print("Checking the admin user on a fresh install...")
    machine.wait_until_succeeds("test \"$(systemctl show -p Result --value n8n-admin.service)\" = success && test \"$(systemctl show -p ActiveState --value n8n-admin.service)\" = inactive", timeout=240)
    machine.wait_until_succeeds("test \"$(sudo -u n8n sqlite3 -batch -init /dev/null /var/lib/n8n/.n8n/database.sqlite \"SELECT COUNT(*) FROM user WHERE email='admin@localhost.com';\")\" = 1", timeout=60)
    # Disabled units are masked: never loaded, never started.
    u = "n8n-community-packages.service"
    load = machine.succeed(f"systemctl show -p LoadState --value {u}").strip()
    started = machine.succeed(f"systemctl show -p ExecMainStartTimestampMonotonic --value {u}").strip()
    assert load == "masked" and started == "0", (load, started)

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
    for p in ["/var/lib/n8n", "/var/lib/n8n/.n8n", "/var/lib/n8n/.n8n/nodes",
              "/var/lib/n8n/anki-decks", "/var/lib/n8n/jobs", "/var/lib/n8n/cache"]:
        assert mode(p) == "700 n8n n8n", f"{p}: {mode(p)}"
    machine.succeed("test ! -e /var/lib/n8n/.n8n/config || test \"$(stat -c '%a %U' /var/lib/n8n/.n8n/config)\" = '600 n8n'")
    machine.succeed("test -z \"$(find /var/lib/n8n -xdev -user root -print -quit)\"")

    # 7. The root setup never hands a writable descriptor to an n8n process: the env
    # writer's fd is closed for every command run as n8n. A probe run through the same
    # helper reports the descriptors it inherits, and the setup unit's journal must not
    # show the temporary env file among them.
    print("Checking no descriptor crosses to n8n...")
    machine.succeed("systemctl stop n8n-workflow-sync.service n8n.service")
    machine.succeed("systemctl start n8n.service")
    machine.wait_for_unit("n8n.service")
    out = machine.succeed("journalctl -u n8n-setup.service -b --no-pager -o cat")
    assert "fd-probe:" in out, out
    assert "n8n-setup" not in out.split("fd-probe:")[-1].split("\n")[0], out
    machine.succeed("systemctl stop n8n.service")

    # 8. A root-owned SQLite sidecar left by an older setup goes back to n8n.
    print("Checking the database sidecar hand-back...")
    machine.succeed("touch /var/lib/n8n/.n8n/database.sqlite-journal && chown root:root /var/lib/n8n/.n8n/database.sqlite-journal")
    machine.succeed("systemctl start n8n.service")
    machine.wait_for_unit("n8n.service")
    assert machine.succeed("stat -c '%U' /var/lib/n8n/.n8n/database.sqlite-journal 2>/dev/null || echo gone").strip() in ("n8n", "gone")
    machine.succeed("systemctl stop n8n.service")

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
    # The credentials copy is removed before any step that can fail, so a refused
    # start leaves none behind.
    machine.succeed("test ! -e /run/n8n-setup/credentials.json")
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
