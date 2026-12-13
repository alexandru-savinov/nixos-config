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
    # The key file as an editor may leave it: surrounding blanks and a CR/LF ending.
    # The service and workflow sync must both see the trimmed key; if sync read it
    # untrimmed, its n8n CLI would refuse the instance's key and the import would fail.
    environment.etc."n8n-encryption-key".text = "  0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \t\r\n";
    # Admin password: a real file (not a store link) so the test can empty and remove it.
    environment.etc."n8n-admin-password" = {
      text = "test-admin-password-12345";
      mode = "0400";
    };

    environment.etc."n8n-credentials.json".text = builtins.toJSON {
      httpHeaderAuth = {
        name = "X-Test-Auth";
        value = "test-credential-value-12345";
      };
    };

    # Test workflow (minimal valid workflow - MUST have stable id!)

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
      # Turns on the .n8n/nodes setup in n8n-setup.service: the fresh-state handoff under
      # UMask 0077 is what this exercises. The installer unit itself is disabled below.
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

  testScript = { nodes, ... }:
    let
      n8nCfg = nodes.machine.services.n8n-tailscale;
      syncUnit = nodes.machine.systemd.services.n8n-workflow-sync;
    in
    ''
      KEY = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
      DB = "/var/lib/n8n/.n8n/database.sqlite"
      SQ = f"sudo -u n8n sqlite3 -batch -init /dev/null {DB}"

      # Every check records its result; the run fails at the end with the full list, so
      # one run shows every failing case.
      failures: list[str] = []
      def check(name, fn):
          try:
              fn()
              print(f"PASS {name}")
          except Exception as e:
              failures.append(name)
              print(f"FAIL {name}: {e}")

      def prop(unit, p):
          return machine.succeed(f"systemctl show -p {p} --value {unit}").strip()

      def mode(p):
          return machine.succeed(f"stat -c '%a %U %G' {p}").strip()

      def start_n8n():
          # Start n8n and wait for its admin oneshot to finish; either failing fails here.
          # The test restarts n8n in quick succession, so the start limit is reset first.
          machine.succeed("systemctl reset-failed n8n-setup.service n8n.service n8n-admin.service")
          machine.succeed("systemctl start n8n.service")
          machine.wait_for_unit("n8n.service")
          machine.succeed("systemctl start n8n-admin.service")

      def stop_n8n():
          machine.succeed("systemctl stop n8n.service")

      def setup_log_count(msg):
          out = machine.succeed(f"journalctl -u n8n-setup.service -o cat --no-pager | grep -cF -- {msg!r} || true")
          return int(out.strip() or "0")

      def refused(msg):
          # A refused start: the start limit is reset first, so the refusal comes from the
          # setup itself (its message is logged once more), and the admin unit never runs.
          machine.succeed("systemctl reset-failed n8n-setup.service n8n.service n8n-admin.service")
          before = setup_log_count(msg)
          admin_before = prop("n8n-admin.service", "InvocationID")
          machine.fail("systemctl start n8n.service")
          machine.wait_until_succeeds(f"test $(journalctl -u n8n-setup.service -o cat --no-pager | grep -cF -- {msg!r}) -gt {before}", timeout=30)
          assert prop("n8n-setup.service", "Result") == "exit-code", prop("n8n-setup.service", "Result")
          assert prop("n8n-admin.service", "InvocationID") == admin_before, "n8n-admin ran after a refused setup"
          machine.succeed("systemctl reset-failed n8n-setup.service n8n.service n8n-admin.service")

      start_all()
      machine.wait_for_unit("n8n.service")
      machine.wait_for_open_port(5678)

      # Workflow sync imports, then restarts n8n (webhook registration). It must run to
      # completion: wait until it has exited, then require a clean exit.
      print("Waiting for workflow sync to finish...")
      machine.wait_until_succeeds("test \"$(systemctl show -p ExecMainExitTimestampMonotonic --value n8n-workflow-sync.service)\" != 0 && test \"$(systemctl show -p ActiveState --value n8n-workflow-sync.service)\" != activating", timeout=600)
      def sync_ok():
          r = (prop("n8n-workflow-sync.service", "Result"), prop("n8n-workflow-sync.service", "ExecMainStatus"))
          assert r == ("success", "0"), r
          log = machine.succeed("journalctl -u n8n-workflow-sync.service -o cat --no-pager")
          assert "Mismatching encryption keys" not in log, log
          assert "Workflow import complete" in log, log
      check("sync completes", sync_ok)
      machine.wait_for_unit("n8n.service")
      machine.wait_for_open_port(5678)

      # 0. Fresh install: n8n-admin claimed the owner placeholder after n8n made its database.
      def admin_fresh():
          machine.wait_until_succeeds("test \"$(systemctl show -p Result --value n8n-admin.service)\" = success && test \"$(systemctl show -p ActiveState --value n8n-admin.service)\" = inactive", timeout=240)
          assert machine.succeed(f"{SQ} \"SELECT COUNT(*) FROM user WHERE email='admin@localhost.com';\"").strip() == "1"
      check("admin claimed on fresh install", admin_fresh)
      def installer_masked():
          u = "n8n-community-packages.service"
          load, started = prop(u, "LoadState"), prop(u, "ExecMainStartTimestampMonotonic")
          assert load == "masked" and started == "0", (load, started)
      check("community installer masked", installer_masked)

      # 0b. Service and sync use the same, trimmed key (the key file is not normalised).
      pid = prop("n8n.service", "MainPID")
      def key_trimmed():
          env = machine.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ | grep '^N8N_ENCRYPTION_KEY='").strip()
          assert env == f"N8N_ENCRYPTION_KEY={KEY}", repr(env)
          cfgkey = machine.succeed("sudo -u n8n jq -r .encryptionKey /var/lib/n8n/.n8n/config").strip()
          assert cfgkey == KEY, repr(cfgkey)
      check("service key trimmed", key_trimmed)
      # The reader both the setup and workflow sync use (module-eval checks sync calls it)
      # returns the trimmed key from the untrimmed fixture.
      def reader_trims():
          reader = "${n8nCfg.readSecretScript}"
          # Both deployed scripts call this exact reader.
          machine.succeed(f"grep -qF {reader} ${n8nCfg.setupScript}")
          machine.succeed(f"grep -qF {reader} ${syncUnit.serviceConfig.ExecStart}")
          out = machine.succeed(f"{reader} /etc/n8n-encryption-key")
          assert out == KEY, repr(out)
      check("shared reader trims the key", reader_trims)

      # 1-2. Credentials
      check("credentials env var", lambda: machine.succeed(f"grep -z 'CREDENTIALS_OVERWRITE_DATA_FILE=/run/n8n-setup/credentials.json' /proc/{pid}/environ"))
      check("credentials readable by n8n", lambda: machine.succeed("sudo -u n8n cat /run/n8n-setup/credentials.json | grep -q 'X-Test-Auth'"))

      # 2b. The runtime env directory is root-owned: n8n reads its credentials only.
      def runtime_dir():
          assert mode("/run/n8n-setup") == "750 root n8n", mode("/run/n8n-setup")
          assert mode("/run/n8n-setup/env") == "600 root root", mode("/run/n8n-setup/env")
          assert mode("/run/n8n-setup/credentials.json") == "640 root n8n", mode("/run/n8n-setup/credentials.json")
          machine.fail("sudo -u n8n touch /run/n8n-setup/x")
          machine.fail("sudo -u n8n mv /run/n8n-setup/env /run/n8n-setup/env.old")
          machine.fail("sudo -u n8n cat /run/n8n-setup/env")
          machine.succeed("test ! -e /run/n8n/env && test ! -e /run/n8n/credentials.json")
      check("runtime dir root-owned", runtime_dir)

      # 4-5. Health and the imported workflow.
      check("health", lambda: machine.wait_until_succeeds("curl -sf http://127.0.0.1:5678/healthz", timeout=120))
      def imported():
          r = machine.succeed(f"{SQ} \"SELECT name FROM workflow_entity WHERE id='test-declarative-import';\"")
          assert "Test Declarative Import" in r, r
      check("workflow imported", imported)

      # 6. State directory modes on a fresh start.
      def state_modes():
          for p in ["/var/lib/n8n", "/var/lib/n8n/.n8n", "/var/lib/n8n/.n8n/nodes",
                    "/var/lib/n8n/anki-decks", "/var/lib/n8n/jobs", "/var/lib/n8n/cache"]:
              assert mode(p) == "700 n8n n8n", f"{p}: {mode(p)}"
          machine.succeed("test \"$(stat -c '%a %U' /var/lib/n8n/.n8n/config)\" = '600 n8n'")
          machine.succeed("test -z \"$(find /var/lib/n8n -xdev -user root -print -quit)\"")
      check("state dir private", state_modes)

      # 7. No descriptor crosses to n8n: the per-start probe (a command run as n8n through
      # the same helper) lists what it inherits; the env temp file is never among them.
      def fd_probe():
          stop_n8n()
          start_n8n()
          out = machine.succeed("journalctl -u n8n-setup.service -b --no-pager -o cat | grep 'fd-probe:' | tail -1")
          assert "fd-probe:" in out and "/run/n8n-setup" not in out, out
      check("no descriptor crosses to n8n", fd_probe)

      # 8. A root-owned SQLite sidecar is handed back by the setup itself (run alone, so
      # nothing else touches the file before the check).
      def sidecar():
          stop_n8n()
          machine.succeed(f"touch {DB}-journal && chown root:root {DB}-journal")
          machine.succeed("systemctl reset-failed n8n-setup.service && systemctl start n8n-setup.service")
          assert machine.succeed(f"stat -c '%U %G' {DB}-journal").strip() == "n8n n8n"
          machine.succeed(f"rm -f {DB}-journal")
          start_n8n()
      check("sqlite sidecar handed back", sidecar)

      # 8d. No root unit loads the env file; rc files in n8n's home are never read on the
      # admin path (n8n-admin runs to completion with both planted).
      def no_rc():
          assert machine.succeed("systemctl show n8n-setup.service n8n-admin.service n8n-workflow-sync.service -p EnvironmentFiles --value").strip() == ""
          stop_n8n()
          machine.succeed("sudo -u n8n sh -c 'mkdir -p /var/lib/n8n/.config/sqlite3 && echo .shell touch /var/lib/n8n/rc-ran > /var/lib/n8n/.config/sqlite3/sqliterc && cp /var/lib/n8n/.config/sqlite3/sqliterc /var/lib/n8n/.sqliterc'")
          start_n8n()
          assert prop("n8n-admin.service", "Result") == "success"
          machine.succeed("test ! -e /var/lib/n8n/rc-ran")
          machine.succeed("rm -r /var/lib/n8n/.config/sqlite3 /var/lib/n8n/.sqliterc")
      check("rc files never read", no_rc)

      # 9. Upgrade from root-owned state: handed back, and n8n starts.
      def upgrade():
          stop_n8n()
          machine.succeed("chown root:root /var/lib/n8n/.n8n/nodes /var/lib/n8n/jobs && chmod 0755 /var/lib/n8n/.n8n/nodes /var/lib/n8n/jobs")
          machine.succeed("chmod 0644 /var/lib/n8n/.n8n/config")
          start_n8n()
          for p in ["/var/lib/n8n/.n8n/nodes", "/var/lib/n8n/jobs"]:
              assert mode(p) == "700 n8n n8n", f"{p}: {mode(p)}"
          assert machine.succeed("stat -c '%a %U' /var/lib/n8n/.n8n/config").strip() == "600 n8n"
      check("upgrade from root-owned state", upgrade)

      # 9a. A missing or empty admin password file stops n8n before it starts.
      def admin_pw_missing():
          stop_n8n()
          machine.succeed("mv /etc/n8n-admin-password /etc/n8n-admin-password.bak")
          try:
              refused("Admin password file not found")
          finally:
              machine.succeed("mv /etc/n8n-admin-password.bak /etc/n8n-admin-password")
      check("missing admin password refused", admin_pw_missing)
      def admin_pw_empty():
          stop_n8n()
          machine.succeed("cp -p /etc/n8n-admin-password /etc/n8n-admin-password.bak && : > /etc/n8n-admin-password")
          try:
              refused("Admin password file is empty")
          finally:
              machine.succeed("mv /etc/n8n-admin-password.bak /etc/n8n-admin-password")
      check("empty admin password refused", admin_pw_empty)

      # 9b. A state-dir symlink to the root-owned runtime dir is refused; that dir stays
      # root:n8n 0750, and no credentials copy is left behind.
      def link_to_runtime():
          stop_n8n()
          machine.succeed("mv /var/lib/n8n/jobs /var/lib/n8n/jobs.real && ln -s /run/n8n-setup /var/lib/n8n/jobs && chown -h n8n:n8n /var/lib/n8n/jobs")
          try:
              refused("/var/lib/n8n/jobs is not a directory")
              assert mode("/run/n8n-setup") == "750 root n8n", mode("/run/n8n-setup")
              machine.succeed("test ! -e /run/n8n-setup/credentials.json")
          finally:
              machine.succeed("rm /var/lib/n8n/jobs && mv /var/lib/n8n/jobs.real /var/lib/n8n/jobs")
      check("symlink to runtime dir refused", link_to_runtime)

      # 10. A symlink planted for .n8n is refused, and its target is untouched.
      def planted_link():
          stop_n8n()
          machine.succeed("install -d -m 0755 -o root -g root /var/lib/outside")
          machine.succeed("mv /var/lib/n8n/.n8n /var/lib/n8n/.n8n.real && ln -s /var/lib/outside /var/lib/n8n/.n8n && chown -h n8n:n8n /var/lib/n8n/.n8n")
          try:
              refused("/var/lib/n8n/.n8n is not a directory")
              assert mode("/var/lib/outside") == "755 root root", mode("/var/lib/outside")
              machine.succeed("test -z \"$(ls -A /var/lib/outside)\"")
          finally:
              machine.succeed("rm /var/lib/n8n/.n8n && mv /var/lib/n8n/.n8n.real /var/lib/n8n/.n8n")
      check("planted symlink refused", planted_link)

      # The tree is back to normal: n8n and its admin start cleanly.
      check("clean restart after the refusals", start_n8n)

      assert not failures, f"failed checks: {failures}"
      print("All n8n declarative tests passed!")
    '';
}
