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
    # The service and workflow sync read it through one shared reader, which must
    # return the bare key (the pinned n8n CLI itself accepts an untrimmed key, so the
    # import alone cannot show a difference).
    environment.etc."n8n-encryption-key".text = "  0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \t\r\n";
    # Admin password: a real file (not a store link) so the test can empty and remove it.
    environment.etc."n8n-admin-password" = {
      # n8n's owner setup requires a digit and an uppercase letter.
      text = "Test-Admin-Password-12345";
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
    environment.systemPackages = [ pkgs.sqlite pkgs.jq pkgs.python3 ];

    # A stand-in for n8n's port while its REST routes are not up yet: healthz answers 200.
    # Mode 404: every other path 404 (the first-boot case). Mode 200: every other path 200
    # with no user in the body (n8n mid-migration). Port 5699: 5679 is n8n's task broker.
    environment.etc."n8n-route-stub.py".text = ''
      import http.server
      import sys

      MODE = sys.argv[1]


      class H(http.server.BaseHTTPRequestHandler):
          def answer(self):
              if self.path.startswith("/healthz"):
                  code, body = 200, b'{"status":"ok"}'
              elif MODE == "200":
                  code, body = 200, b'{"data":{}}'
              else:
                  code, body = 404, b'{"message":"not found"}'
              self.send_response(code)
              self.send_header("Content-Type", "application/json")
              self.end_headers()
              self.wfile.write(body)

          do_GET = answer

          def do_POST(self):
              self.rfile.read(int(self.headers.get("Content-Length") or 0))
              self.answer()


      http.server.HTTPServer(("127.0.0.1", 5699), H).serve_forever()
    '';

    networking.firewall.allowedTCPPorts = [ 5678 ];

    # The fixture's placeholder community package must not reach the real installer
    # (it needs the network and a real package); the test asserts it is absent.
    systemd.services.n8n-community-packages.enable = pkgs.lib.mkForce false;
  };

  testScript = { nodes, ... }:
    let
      n8nCfg = nodes.machine.services.n8n-tailscale;
      syncUnit = nodes.machine.systemd.services.n8n-workflow-sync;
      adminUnit = nodes.machine.systemd.services.n8n-admin;
    in
    ''
      import json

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
      # The reader fails, printing nothing, when its input cannot be read or is empty.
      def reader_fails_closed():
          reader = "${n8nCfg.readSecretScript}"
          rc, out = machine.execute(f"{reader} /nonexistent-key-file 2>/dev/null")
          assert rc != 0 and out == "", (rc, out)
          rc, out = machine.execute(f"printf ' \\r\\n' > /tmp/blank-key && {reader} /tmp/blank-key 2>/dev/null")
          assert rc != 0 and out == "", (rc, out)
      check("reader fails on a missing or blank file", reader_fails_closed)

      # Sync's CLI has the service's privacy settings in its own unit environment.
      def sync_privacy():
          env = prop("n8n-workflow-sync.service", "Environment")
          assert "N8N_DIAGNOSTICS_ENABLED=false" in env and "N8N_VERSION_NOTIFICATIONS_ENABLED=false" in env, env
      check("sync privacy settings", sync_privacy)

      # The admin can log in with the fixture password (as the community-packages unit does).
      def login(pwfile):
          # The password goes in on stdin (jq builds the JSON); returns the user id or "".
          # A refused connection (n8n still starting) is "" too, so login_eventually retries it.
          rc, out = machine.execute(f"jq -Rs --arg e admin@localhost.com '{{emailOrLdapLoginId: $e, password: .}}' < {pwfile} | curl -s -X POST -H 'Content-Type: application/json' -d @- http://127.0.0.1:5678/rest/login")
          if rc != 0:
              return ""
          try:
              return str((json.loads(out).get("data") or {}).get("id") or "")
          except ValueError:
              return ""
      def login_eventually(pwfile, tries=30):
          # REST routes come up shortly after healthz.
          for _ in range(tries):
              uid = login(pwfile)
              if uid:
                  return uid
              machine.sleep(2)
          return ""
      def admin_login():
          assert login_eventually("/etc/n8n-admin-password"), "no user id from login"
      check("admin login returns the user id", admin_login)

      # Owner setup is closed: an unauthenticated request is refused, and the admin is unchanged.
      def owner_setup_refused():
          code = machine.succeed("""curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"email":"other@example.com","firstName":"O","lastName":"T","password":"Other-Password-99"}' http://127.0.0.1:5678/rest/owner/setup""").strip()
          assert code != "200", code
          assert machine.succeed(f"{SQ} \"SELECT COUNT(*) FROM user WHERE email='other@example.com';\"").strip() == "0"
          assert login("/etc/n8n-admin-password"), "admin login failed after the owner-setup request"
      check("owner setup refused after sync restart", owner_setup_refused)

      # A new password in the file takes effect on the next start. That start is the
      # existing-install path: it updates the password and never calls owner setup, and
      # owner setup stays closed afterwards.
      def rotation():
          stop_n8n()
          machine.succeed("cp -p /etc/n8n-admin-password /etc/n8n-admin-password.orig && printf 'Rotated-Password-678' > /etc/n8n-admin-password")
          try:
              start_n8n()
              inv = prop("n8n-admin.service", "InvocationID")
              log = machine.succeed(f"journalctl -o cat --no-pager _SYSTEMD_INVOCATION_ID={inv}")
              assert "Updated the admin user password" in log and "Set up the n8n owner" not in log, log
              assert login_eventually("/etc/n8n-admin-password"), "the new password does not log in"
              assert not login("/etc/n8n-admin-password.orig"), "the old password still logs in"
              owner_setup_refused()
          finally:
              machine.succeed("mv /etc/n8n-admin-password.orig /etc/n8n-admin-password")
              stop_n8n()
              start_n8n()
          assert login_eventually("/etc/n8n-admin-password"), "the restored password does not log in"
      check("password rotation on the existing-install path", rotation)

      # 1-2. Credentials
      # The rotation check restarted n8n, so the main PID is read again here.
      check("credentials env var", lambda: machine.succeed(f"grep -z 'CREDENTIALS_OVERWRITE_DATA_FILE=/run/n8n-setup/credentials.json' /proc/{prop('n8n.service', 'MainPID')}/environ"))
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

      # Upgrade-path modes: state an older generation left group- or world-readable is
      # private after the next start, and an unprivileged user cannot read it.
      def upgrade_modes():
          stop_n8n()
          machine.succeed(f"chmod 0755 /var/lib/n8n /var/lib/n8n/.n8n && chmod 0644 /var/lib/n8n/.n8n/config {DB}")
          start_n8n()
          for p, m in [("/var/lib/n8n", "700"), ("/var/lib/n8n/.n8n", "700"), ("/var/lib/n8n/.n8n/config", "600"), (DB, "600")]:
              got = machine.succeed(f"stat -c '%a' {p}").strip()
              assert got == m, (p, got)
          machine.fail("sudo -u nobody test -r /var/lib/n8n/.n8n/config")
          machine.fail(f"sudo -u nobody test -r {DB}")
      check("upgrade-path modes", upgrade_modes)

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

      # Restarting n8n while its admin step is still running is not a failure: the
      # stopped oneshot ends with Result=signal (SIGTERM), and n8n must come back up with
      # a new process; the admin step then completes and the admin logs in. The hold is
      # in the main process (a drop-in wraps the unit's own script).
      def restart_during_admin():
          stop_n8n()
          machine.succeed("touch /run/n8n-admin-hold && mkdir -p /run/systemd/system/n8n-admin.service.d && printf '[Service]\\nExecStart=\\nExecStart=/bin/sh -c \"while test -e /run/n8n-admin-hold; do sleep 1; done; exec ${adminUnit.serviceConfig.ExecStart}\"\\n' > /run/systemd/system/n8n-admin.service.d/hold.conf && systemctl daemon-reload")
          try:
              machine.succeed("systemctl reset-failed n8n-setup.service n8n.service n8n-admin.service")
              machine.succeed("systemctl start n8n.service")
              machine.wait_until_succeeds("test \"$(systemctl show -p ActiveState --value n8n-admin.service)\" = activating", timeout=60)
              old_pid = prop("n8n.service", "MainPID")
              machine.succeed("systemctl restart n8n.service")
              machine.sleep(5)
              machine.succeed("systemctl is-active --quiet n8n.service")
              new_pid = prop("n8n.service", "MainPID")
              assert new_pid not in ("0", old_pid), (old_pid, new_pid)
              machine.wait_until_succeeds("test \"$(systemctl show -p ActiveState --value n8n-admin.service)\" = activating", timeout=60)
              machine.succeed("rm /run/n8n-admin-hold")
              machine.wait_until_succeeds("test \"$(systemctl show -p ActiveState --value n8n-admin.service)\" = inactive", timeout=240)
              assert prop("n8n-admin.service", "Result") == "success", prop("n8n-admin.service", "Result")
              machine.succeed("systemctl is-active --quiet n8n.service")
              assert login_eventually("/etc/n8n-admin-password"), "no login after the restart"
          finally:
              machine.succeed("rm -f /run/n8n-admin-hold && rm -r /run/systemd/system/n8n-admin.service.d && systemctl daemon-reload")
          start_n8n()
      check("restart during the admin step keeps n8n", restart_during_admin)

      # A short write lock held by another writer delays the admin step (the existing-
      # install path, which updates the password) but neither fails it nor stops n8n.
      # BEGIN IMMEDIATE blocks writers only, so the step's reads pass and its UPDATE
      # meets the lock.
      # Absolute paths: a systemd-run unit has no NixOS PATH (a bare sleep is not found
      # and the lock would end at once). The holder must still be active at the start.
      def admin_waits_for_lock():
          machine.succeed(f"systemd-run --unit=n8n-lock-holder -p User=n8n sh -c \"(echo 'BEGIN IMMEDIATE;'; /run/current-system/sw/bin/sleep 8; echo 'COMMIT;') | /run/current-system/sw/bin/sqlite3 -batch -init /dev/null {DB}\"")
          machine.sleep(2)
          machine.succeed("systemctl is-active --quiet n8n-lock-holder.service")
          machine.succeed("systemctl reset-failed n8n-admin.service; systemctl start n8n-admin.service")
          assert prop("n8n-admin.service", "Result") == "success", prop("n8n-admin.service", "Result")
          machine.sleep(3)
          machine.succeed("systemctl is-active --quiet n8n.service")
          assert login_eventually("/etc/n8n-admin-password"), "no login after the locked update"
      check("admin step waits out a write lock", admin_waits_for_lock)

      # A failed admin step stops n8n: forced here with a runtime drop-in.
      def admin_failure_stops_n8n():
          stop_n8n()
          machine.succeed("mkdir -p /run/systemd/system/n8n-admin.service.d && printf '[Service]\\nExecStartPre=/run/current-system/sw/bin/false\\n' > /run/systemd/system/n8n-admin.service.d/fail.conf && systemctl daemon-reload")
          try:
              machine.succeed("systemctl reset-failed n8n-setup.service n8n.service n8n-admin.service")
              machine.execute("systemctl start n8n.service")
              machine.wait_until_succeeds("test \"$(systemctl show -p Result --value n8n-admin.service)\" = exit-code", timeout=60)
              machine.wait_until_succeeds("! systemctl is-active --quiet n8n.service", timeout=60)
              machine.sleep(5)
              machine.fail("systemctl is-active --quiet n8n.service")
          finally:
              machine.succeed("rm -r /run/systemd/system/n8n-admin.service.d && systemctl daemon-reload")
      check("failed admin step stops n8n", admin_failure_stops_n8n)

      # A password file with surrounding blanks: the trimmed value is the password, on a
      # fresh install (owner setup over REST) and after a restart (the existing-install
      # update). The database is reset here to get a fresh install.
      def fresh_install_trimmed():
          stop_n8n()
          machine.succeed("cp -p /etc/n8n-admin-password /etc/n8n-admin-password.orig && printf '  Fresh-Password-135 \\n' > /etc/n8n-admin-password && printf 'Fresh-Password-135' > /tmp/pw-trimmed")
          try:
              machine.succeed(f"rm -f {DB} {DB}-wal {DB}-shm {DB}-journal")
              start_n8n()
              inv = prop("n8n-admin.service", "InvocationID")
              assert "Set up the n8n owner" in machine.succeed(f"journalctl -o cat --no-pager _SYSTEMD_INVOCATION_ID={inv}")
              assert login_eventually("/tmp/pw-trimmed"), "fresh install: the trimmed password does not log in"
              stop_n8n()
              start_n8n()
              assert login_eventually("/tmp/pw-trimmed"), "after a restart: the trimmed password does not log in"
          finally:
              machine.succeed("mv /etc/n8n-admin-password.orig /etc/n8n-admin-password && rm -f /tmp/pw-trimmed")
              stop_n8n()
              start_n8n()
      check("fresh install trims the admin password", fresh_install_trimmed)

      # A first start whose REST routes are not ready: on a fresh database, healthz answers
      # while owner setup answers from a stub (behind a loopback redirect) until `hold`
      # seconds after the stub's first owner-setup request. The first admin run must
      # wait it out: it succeeds, n8n keeps its process, nothing is stopped, and the
      # admin logs in. The stub's log proves it answered owner setup with `mode`.
      def stubbed_first_start(mode, hold):
          ipt = "/run/current-system/sw/bin/iptables"
          redirect = "-t nat OUTPUT -p tcp -d 127.0.0.1 --dport 5678 -j REDIRECT --to-ports 5699"
          stub = f"n8n-route-stub-{mode}"
          stop_n8n()
          machine.succeed(f"rm -f {DB} {DB}-wal {DB}-shm {DB}-journal")
          # The port must belong to this stub: a listener left over from an earlier run
          # would answer with the wrong mode while this one dies on EADDRINUSE. So the
          # port must be free first, and the listener must be this unit's main process.
          machine.wait_for_closed_port(5699, timeout=30)
          machine.succeed(f"systemd-run --unit={stub} /run/current-system/sw/bin/python3 /etc/n8n-route-stub.py {mode}")
          machine.wait_until_succeeds(
              f"pid=$(systemctl show -p MainPID --value {stub}.service) && [ \"$pid\" -gt 0 ] && "
              f"/run/current-system/sw/bin/ss -Hltnp 'sport = :5699' | grep -q \"pid=$pid,\"",
              timeout=60,
          )
          machine.succeed(f"{ipt} {redirect.replace('OUTPUT', '-I OUTPUT')}")
          try:
              machine.succeed("systemctl reset-failed n8n-setup.service n8n.service n8n-admin.service")
              machine.succeed("systemctl start n8n.service")
              pid = prop("n8n.service", "MainPID")
              machine.wait_until_succeeds("test \"$(systemctl show -p ActiveState --value n8n-admin.service)\" = activating", timeout=60)
              inv = prop("n8n-admin.service", "InvocationID")
              machine.wait_until_succeeds(f"journalctl -o cat --no-pager -u {stub}.service | grep -q 'POST /rest/owner/setup'", timeout=280)
              machine.succeed(f"systemd-run --unit={stub}-restore --on-active={hold} {ipt} {redirect.replace('OUTPUT', '-D OUTPUT')}")
              machine.wait_until_succeeds("test \"$(systemctl show -p ActiveState --value n8n-admin.service)\" != activating", timeout=300)
              log = machine.succeed(f"journalctl -o cat --no-pager _SYSTEMD_INVOCATION_ID={inv}")
              assert prop("n8n-admin.service", "Result") == "success", (prop("n8n-admin.service", "Result"), log)
              assert "stopping n8n" not in log, log
              assert "Set up the n8n owner" in log, log
              assert prop("n8n.service", "MainPID") == pid, (pid, prop("n8n.service", "MainPID"))
              assert int(machine.succeed(f"journalctl -o cat --no-pager -u {stub}.service | grep -c 'POST /rest/owner/setup.* {mode} '").strip()) >= 1
              assert login_eventually("/etc/n8n-admin-password"), "no login after the stubbed first start"
          finally:
              machine.execute(f"{ipt} {redirect.replace('OUTPUT', '-D OUTPUT')}")
              # One unit per call: the restore timer is gone once it has fired, and a
              # stop that names a unit that is not loaded enqueues nothing, so the
              # stub would keep the port.
              for unit in (f"{stub}.service", f"{stub}-restore.timer"):
                  machine.execute(f"systemctl stop {unit}")
              for unit in (f"{stub}.service", f"{stub}-restore.service"):
                  machine.execute(f"systemctl reset-failed {unit}")
              machine.wait_for_closed_port(5699, timeout=30)
      # Routes 404 for 70 s after the first owner-setup request (the old 60 s retry gave up).
      check("slow first start keeps n8n", lambda: stubbed_first_start("404", 70))
      # Owner setup answers 200 with no user for 10 s (n8n mid-migration): not done, retried.
      check("owner setup 200 without a user is retried", lambda: stubbed_first_start("200", 10))

      # The tree is back to normal: n8n and its admin start cleanly.
      check("clean restart after the refusals", start_n8n)

      # Tripwire: over the whole run, n8n-admin's failure handler fired exactly once (the
      # forced failure above). Any other firing (a slow start, a restart, a lock) would
      # otherwise be hidden by a later restart.
      def admin_failed_once():
          n = int(machine.succeed("journalctl -o cat --no-pager | grep -c 'n8n-admin failed' || true").strip())
          assert n == 1, f"'n8n-admin failed' logged {n} times, expected 1"
      check("n8n-admin failure handler fired only when forced", admin_failed_once)

      assert not failures, f"failed checks: {failures}"
      print("All n8n declarative tests passed!")
    '';
}
