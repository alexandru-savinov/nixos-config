{ pkgs }:

# The sessions rule end to end on a real journal: tailscaled lines are written
# by a transient unit named tailscaled.service (so journald stamps
# _SYSTEMD_UNIT itself), declarations by `logger -t choir-diag` run as the
# diag account (journald stamps _UID). Then the real soc-alarm-sessions unit,
# its ExecStopPost stamps and vigil's paging contracts are checked.
let
  vigil = pkgs.callPackage ../pkgs/vigil.nix { };
  sessionsContract = ../hosts/sancta-choir/vigil-contracts/soc-sessions.toml;
  healthContract = ../hosts/sancta-choir/vigil-contracts/soc-sessions-health.toml;
  noteContract = ../hosts/sancta-choir/vigil-contracts/soc-sessions-note.toml;
  capturePage = pkgs.writeShellScript "capture-soc-page" ''
    if [ "''${2:-}" != --chataction ]; then
      ${pkgs.coreutils}/bin/cat >> /tmp/soc-pages
    fi
  '';
  node = "mac.example-tailnet.ts.net.";
  tsUser = "owner@example";
in
pkgs.testers.runNixOSTest {
  name = "soc-sessions";
  nodes.machine = { lib, ... }: {
    imports = [ ../modules/services/soc-vigil-alarms.nix ];
    virtualisation.memorySize = 1024;
    system.stateVersion = "25.11";

    # The module's other evaluators need these; this test runs only sessions.
    security.auditd.enable = true;
    security.audit = {
      enable = true;
      rules = [
        "-w /run/agenix-canary -p rwa -k agenix-secrets"
        "-w /etc/sudoers -p wa -k sudoers"
      ];
    };
    services.crowdsec.enable = true;
    services.fail2ban.enable = true;
    services.fail2ban.ignoreIP = [ "100.64.0.0/10" ];
    systemd.services.crowdsec.wantedBy = lib.mkForce [ ];
    systemd.timers.soc-alarm-bans.wantedBy = lib.mkForce [ ];
    systemd.timers.soc-alarm-audit.wantedBy = lib.mkForce [ ];
    systemd.timers.soc-audit-watchdog.wantedBy = lib.mkForce [ ];
    # Started by hand below, so every run is a deliberate step.
    systemd.timers.soc-alarm-sessions.wantedBy = lib.mkForce [ ];

    # A normal account, as on the server: its lines go to a journal of its own.
    users.users.diag = { isNormalUser = true; group = "diag"; };
    users.groups.diag = { };

    services.soc-vigil-alarms = {
      enable = true;
      sessions = {
        enable = true;
        known = [ "sancta:${node}:${tsUser}" ];
        declarer = [ "${node}:${tsUser}" ];
        # Short, so a run a few seconds after a session judges it.
        settle = 2;
      };
    };
  };

  testScript = ''
    import itertools
    seq = itertools.count(1)
    state = "/var/lib/soc-vigil-alarms"

    def session(user, uid, ip="100.64.0.9", audit_word="SSH login", as_user=None):
        sid = f"sess-test-{next(seq):04d}"
        lines = [
            f'ssh-session({sid}): handling new SSH connection from ${tsUser} ({ip}) to ssh-user "{user}"',
            f'ssh-session({sid}): access granted to ${tsUser} as ssh-user "{user}"',
            f"audit: {audit_word}: user={user} uid={uid} from={ip} ts_user=${tsUser} node=${node}",
        ]
        machine.succeed("cat > /tmp/ts-lines <<'LINES'\n" + "\n".join(lines) + "\nLINES")
        # sleep keeps the process alive so journald can attribute the stream.
        if as_user is None:
            machine.succeed("systemd-run --unit=tailscaled --collect --wait -p Type=oneshot ${pkgs.runtimeShell} -c '${pkgs.coreutils}/bin/cat /tmp/ts-lines; ${pkgs.coreutils}/bin/sleep 1'")
        else:
            # A non-root process in the unit's cgroup, as in a Tailscale-SSH
            # session: through its stdout stream and through syslog.
            machine.succeed("chmod 644 /tmp/ts-lines")
            machine.succeed(f"systemd-run --unit=tailscaled --uid={as_user} --collect --wait -p Type=oneshot ${pkgs.runtimeShell} -c '${pkgs.coreutils}/bin/cat /tmp/ts-lines; ${pkgs.util-linux}/bin/logger -t tailscaled -f /tmp/ts-lines; ${pkgs.coreutils}/bin/sleep 1'")
        machine.succeed("sleep 6")  # past the settle time and the 2 s a login line may follow its connection line

    def declare(minutes, reason, as_user="diag"):
        machine.succeed(f"systemd-run --uid={as_user} --collect --wait -p Type=oneshot ${pkgs.util-linux}/bin/logger -t choir-diag -- 'expect {minutes} {reason}'")
        machine.succeed("sleep 1")

    def mtime(name):
        return int(machine.succeed(f"stat -c %Y {state}/{name}").strip())

    machine.wait_for_unit("multi-user.target")
    # The rule wants a journal that reaches back about a day. Three days pass
    # at once, so the lines written while booting are old enough.
    machine.execute("systemctl stop systemd-timesyncd.service")
    machine.succeed("journalctl --sync; date -s '+3 days'; logger 'three days later'; journalctl --sync")

    with subtest("first run takes a baseline and stamps both clean"):
        session("root", 0)  # before the baseline: never judged
        machine.succeed("sleep 1")
        machine.succeed("systemctl start soc-alarm-sessions.service")
        assert mtime("sessions-hits-clean") > 1
        assert mtime("sessions-clean") > 1

    with subtest("G2 known case: account sancta from the known node is quiet and noted"):
        session("sancta", 993)
        machine.succeed("systemctl start soc-alarm-sessions.service")
        assert mtime("sessions-hits-clean") > 1
        machine.succeed(f"grep -c '\"known\": true' {state}/sessions-declared.jsonl | grep -qx 1")
        assert mtime("sessions-declared-clean") > 1  # known: recorded, no note

    with subtest("G1 declared by diag: a root session is quiet and noted with its reason"):
        # The reason "known" on purpose (Mythos r1 B1 on #792): a declaration
        # with that reason is still a declaration and must send the note.
        declare(1, "known")
        session("root", 0)
        machine.succeed("systemctl start soc-alarm-sessions.service")
        assert mtime("sessions-hits-clean") > 1
        machine.succeed(f"grep '\"reason\": \"known\"' {state}/sessions-declared.jsonl | grep '\"user\": \"root\"' | grep -c '\"known\": false' | grep -qx 1")
        machine.succeed("journalctl -u soc-alarm-sessions.service -o cat | grep -q '^sessions: declared '")
        assert mtime("sessions-declared-clean") == 1
        # Read from the account's own journal, and kept by the rule.
        machine.fail("journalctl --system -t choir-diag -o cat | grep -q '^expect 1 known$'")
        machine.succeed(f"grep -Eqx '[0-9]+ expect 1 known' {state}/sessions.declarations")

    with subtest("vigil sends the declared session as a note, not an incident"):
        machine.succeed("mkdir -p /tmp/c3 /tmp/v3 && cp ${noteContract} /tmp/c3/soc-sessions-note.toml")
        machine.execute("STATE_DIRECTORY=/tmp/v3 VIGIL_SAY=1 VIGIL_BIN=${capturePage} ${vigil}/bin/vigil check /tmp/c3 --expect 1")
        machine.succeed("grep '\"nume\":\"soc-sessions-note\"' /tmp/soc-pages | grep -q '\"nivel\":\"nota\"'")
        machine.succeed("rm -f /tmp/soc-pages")

    with subtest("only tailscaled's own root stdout stream counts as tailscaled"):
        session("forgeduser", 4321, ip="100.64.0.12", as_user="nobody")
        machine.succeed("journalctl _SYSTEMD_UNIT=tailscaled.service _UID=$(id -u nobody) -o cat | grep -q forgeduser")
        machine.succeed("systemctl start soc-alarm-sessions.service")
        assert mtime("sessions-hits-clean") > 1
        machine.fail("journalctl -u soc-alarm-sessions.service -o cat | grep -F forgeduser")

    with subtest("R1/R2 a declaration from another account counts for nothing: the session pages"):
        # Let the 1-minute diag declaration expire first.
        machine.succeed("sleep 62")
        declare(30, "forged", as_user="nobody")
        session("newaccount", 1234, ip="100.64.0.10")
        machine.fail("systemctl start soc-alarm-sessions.service")
        machine.succeed("test \"$(systemctl show soc-alarm-sessions.service -p ExecMainStatus --value)\" = 1")
        machine.succeed("journalctl -u soc-alarm-sessions.service -o cat | grep '^ALARM session ' | grep -F newaccount")
        assert mtime("sessions-hits-clean") == 1
        assert mtime("sessions-clean") > 1

    with subtest("vigil pages on the red hit stamp"):
        machine.succeed("mkdir -p /tmp/c1 /tmp/v1 && cp ${sessionsContract} /tmp/c1/soc-sessions.toml")
        machine.fail("STATE_DIRECTORY=/tmp/v1 VIGIL_SAY=1 VIGIL_BIN=${capturePage} ${vigil}/bin/vigil check /tmp/c1 --expect 1")
        machine.succeed("grep -q '\"nume\":\"soc-sessions\"' /tmp/soc-pages")
        machine.succeed("grep -q '\"tranzitie\":\"open\"' /tmp/soc-pages")

    with subtest("R5 a changed tailscaled wording is an evaluator error and reds health at once"):
        session("root", 0, ip="100.64.0.11", audit_word="SSH session")
        machine.fail("systemctl start soc-alarm-sessions.service")
        # 3 = error bit 2 plus bit 1: the R1/R2 hit is still inside its hold.
        machine.succeed("test \"$(systemctl show soc-alarm-sessions.service -p ExecMainStatus --value)\" = 3")
        assert mtime("sessions-hits-clean") == 1
        machine.succeed("journalctl -u soc-alarm-sessions.service -o cat | grep -q '^EVALUATOR ERROR (sessions)'")
        assert mtime("sessions-clean") == 1

    with subtest("R4 a stopped evaluator: the health stamp goes stale and vigil pages"):
        # NixOS units live in /etc, so `mask` cannot replace them; stop it.
        machine.succeed("systemctl stop soc-alarm-sessions.timer")
        machine.fail("systemctl is-active --quiet soc-alarm-sessions.timer")
        machine.succeed(f"touch -d '20 minutes ago' {state}/sessions-clean")
        machine.succeed("rm -f /tmp/soc-pages; mkdir -p /tmp/c2 /tmp/v2 && cp ${healthContract} /tmp/c2/soc-sessions-health.toml")
        machine.fail("STATE_DIRECTORY=/tmp/v2 VIGIL_SAY=1 VIGIL_BIN=${capturePage} ${vigil}/bin/vigil check /tmp/c2 --expect 1")
        machine.succeed("grep -q '\"nume\":\"soc-sessions-health\"' /tmp/soc-pages")
  '';
}
