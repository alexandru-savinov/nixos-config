# The failed-units stamp that vigil's `units-failed` contract reads, driven both ways
# against the real unit: a house with no failed unit refreshes the stamp to now;
# one failed unit sets it to epoch + 1 s (vigil reads that as picat on its next tick);
# clearing the failure refreshes it again. The vigil account can stat the stamp
# but owns nothing the stamp unit runs.
{ pkgs }:

pkgs.testers.runNixOSTest {
  name = "vigil-units-stamp";
  globalTimeout = 600;
  nodes.machine = { ... }: {
    imports = [ ../modules/services/vigil-units-stamp.nix ];
    system.stateVersion = "25.11";
    users.groups.vigil = { };
    users.users.vigil = { isSystemUser = true; group = "vigil"; };
    services.vigil-units-stamp = { enable = true; ignoreUnits = [ "own-alarm.service" ]; };
    systemd.services.own-alarm = {
      description = "Fixture unit whose failed state is reported elsewhere";
      serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.coreutils}/bin/false"; };
    };
    systemd.services.always-fails = {
      description = "Fixture unit that fails on demand";
      serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.coreutils}/bin/false"; };
    };
  };

  testScript = ''
    stamp = "/var/lib/vigil-units/no-failed-units"

    def mtime():
        return int(machine.succeed(f"stat -c %Y {stamp}").strip())

    def run_stamp():
        machine.succeed("systemctl start vigil-units-stamp.service")
        machine.succeed("test \"$(systemctl show -p Result --value vigil-units-stamp.service)\" = success")

    machine.wait_for_unit("multi-user.target")
    machine.succeed("systemctl reset-failed")
    machine.succeed("systemctl list-timers --all | grep -q vigil-units-stamp.timer")

    with subtest("no failed unit: the stamp is fresh"):
        run_stamp()
        now = int(machine.succeed("date +%s").strip())
        assert now - mtime() < 60, f"stamp not fresh: {now - mtime()} s old"

    with subtest("the vigil account can stat the stamp"):
        machine.succeed(f"runuser -u vigil -- stat -c %Y {stamp}")

    with subtest("one failed unit: the stamp drops to epoch + 1 s and names the unit"):
        machine.fail("systemctl start always-fails.service")
        run_stamp()
        assert mtime() == 1, f"stamp mtime {mtime()}, want 1"
        machine.succeed("journalctl -u vigil-units-stamp.service --no-pager | grep -q 'failed: always-fails.service'")

    with subtest("failure cleared: the stamp is fresh again"):
        machine.succeed("systemctl reset-failed always-fails.service")
        run_stamp()
        now = int(machine.succeed("date +%s").strip())
        assert now - mtime() < 60, f"stamp not fresh after reset: {now - mtime()} s old"

    with subtest("an ignored failed unit leaves the stamp fresh, and is still named"):
        machine.fail("systemctl start own-alarm.service")
        run_stamp()
        now = int(machine.succeed("date +%s").strip())
        assert now - mtime() < 60, f"ignored unit made the stamp stale: {now - mtime()} s old"
        machine.succeed("journalctl -u vigil-units-stamp.service --no-pager | grep -q 'ignored: own-alarm.service'")

    with subtest("another unit failing next to an ignored one still drops the stamp"):
        machine.fail("systemctl start always-fails.service")
        run_stamp()
        assert mtime() == 1, f"stamp mtime {mtime()}, want 1"
        machine.succeed("systemctl reset-failed")

    with subtest("the stamp unit runs as its own account, not as vigil or root"):
        user = machine.succeed("systemctl show -p User --value vigil-units-stamp.service").strip()
        assert user == "vigil-units", f"User={user}"
  '';
}
