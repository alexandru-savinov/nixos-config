# Real SSH, PAM, the installed command gate, and socket activation. Telegram
# is replaced by a local capture function. Keys are generated inside the VM.
{ pkgs }:

let
  fixturePython = pkgs.python3.withPackages (ps: [ ps.paramiko ]);
in
pkgs.testers.runNixOSTest {
  name = "errorflow-alert";
  # A passing run takes about 3 minutes in CI. The default limit is an hour,
  # so a hang ran on until the hosted runner was lost and no log was kept
  # (I-153). Stop the test after 10 minutes so it fails with its log instead.
  globalTimeout = 600;
  nodes.choir = { config, lib, ... }:
    let
      package = lib.removeSuffix "/bin/errorflow-alert-gate" config.users.users.errorflow-alert.shell;
      capture = pkgs.writeText "capture-errorflow-alert.py" ''
        import os
        from pathlib import Path
        import runpy

        module = runpy.run_path("${package}/bin/errorflow-alert-send")

        def send(message):
            with (Path(os.environ["STATE_DIRECTORY"]) / "messages").open("a") as file:
                file.write(message + "\n")
            return True

        sender = module["sender"]
        sender.__globals__["telegram_sender"] = lambda *_: send
        raise SystemExit(sender())
      '';
      command = "${pkgs.python3}/bin/python3 -I ${capture}";
    in
    {
      imports = [ ../hosts/sancta-choir/ssh-admin.nix ];
      options.age.secrets = lib.mkOption { type = lib.types.attrs; };
      config = {
        system.stateVersion = "25.11";
        services.openssh = {
          enable = true;
          openFirewall = false;
          settings = {
            UsePAM = true;
            PasswordAuthentication = false;
          };
        };
        services.errorflow-alert = {
          enable = true;
          tailscaleSshAclChecked = true;
          # Stand-in public blob. The VM replaces just the key at runtime.
          publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI${lib.concatStrings (lib.replicate 43 "A")} fixture";
        };
        networking.firewall.trustedInterfaces = [ "tailscale0" ];
        sancta-choir.adminKeys.macAddresses = [ "100.64.0.9" "fd7a:115c:a1e0::9" ];
        age.secrets.backup-telegram-env = {
          path = "/run/relay-test-credential";
          owner = "root";
          group = "root";
          mode = "0400";
        };
        systemd.services.errorflow-alert-send.serviceConfig.ExecStart = lib.mkForce command;
        systemd.services.errorflow-alert-overflow.serviceConfig.ExecStart = lib.mkForce "${command} --overflow";
      };
    };

  testScript = ''
    import shlex

    start_all()
    choir.wait_for_unit("sshd.service")
    choir.succeed("""
        set -e
        ip netns add relay-peer
        ip link add tailscale0 type veth peer name relay-peer netns relay-peer
        ip addr add 100.64.0.1/30 dev tailscale0
        ip -6 addr add fd7a:115c:a1e0::1/64 dev tailscale0 nodad
        ip link set tailscale0 up
        ip -n relay-peer addr add 100.64.0.2/30 dev relay-peer
        ip -n relay-peer -6 addr add fd7a:115c:a1e0::2/64 dev relay-peer nodad
        ip -n relay-peer link set relay-peer up
    """)
    choir.wait_for_unit("errorflow-alert-sshd.service")
    choir.wait_for_unit("errorflow-alert.socket")
    choir.wait_for_unit("errorflow-alert-overflow.timer")
    choir.succeed("ip addr add 100.64.0.9/32 dev lo; ip addr add 100.64.0.10/32 dev lo")
    choir.succeed('umask 077; for key in relay owner; do ssh-keygen -q -t ed25519 -N "" -f "/tmp/$key-key"; done')
    credential = (
        r"""umask 377; printf 'TELEGRAM_BOT_TOKEN=%s:%s\nTELEGRAM_CHAT_ID=%s\n' """
        r""" "$$" "$(tr -d - </proc/sys/kernel/random/uuid)" "$$" > /run/relay-test-credential"""
    )
    key_file = "/etc/ssh/authorized_keys.errorflow-alert-2223"
    choir.succeed(
        f"""sed 's/ ssh-ed25519 .*//' {key_file} > /tmp/options
        printf '%s %s\\n' "$(cat /tmp/options)" "$(cat /tmp/relay-key.pub)" > /tmp/key
        install -o root -g root -m 0444 /tmp/key {key_file}
        printf 'from="100.64.0.9" %s\n' "$(cat /tmp/owner-key.pub)" > /tmp/owner-authorized-key
        mkdir -p /etc/ssh/authorized_keys.d
        install -o root -g root -m 0444 /tmp/owner-authorized-key /etc/ssh/authorized_keys.d/alexandru
        test "$(stat -c '%a:%U:%G' /run/errorflow-alert.sock)" = '600:errorflow-alert:errorflow-alert'
        """
    )
    choir.succeed(
        """pub=$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)
        printf '[127.0.0.1]:2223 %s\\n[127.0.0.1]:2222 %s\\n127.0.0.1 %s\\n' "$pub" "$pub" "$pub" > /tmp/pins
        printf '[127.0.0.1]:2223 %s\\n' "$(cat /tmp/relay-key.pub)" > /tmp/wrong-pin
        """
    )

    options = (
        "-F /dev/null -i /tmp/relay-key -oBatchMode=yes -oIdentitiesOnly=yes "
        "-oStrictHostKeyChecking=yes -oHostKeyAlgorithms=ssh-ed25519 "
        "-oGlobalKnownHostsFile=/dev/null -oConnectTimeout=3"
    )
    target = "errorflow-alert@127.0.0.1"

    def ssh(port=2223, source="100.64.0.9", pin="/tmp/pins"):
        return f"ssh -n {options} -oUserKnownHostsFile={pin} -b {source} -p {port}"

    def sshd_cursor():
        cursor = choir.succeed(
            "journalctl -u sshd.service -n 1 -o cat --show-cursor | sed -n 's/^-- cursor: //p'"
        ).strip()
        assert cursor
        return cursor

    def wait_for_sshd_log(cursor, message):
        choir.wait_until_succeeds(
            f"journalctl -u sshd.service --after-cursor={shlex.quote(cursor)} -o cat"
            f" | grep -F -- {shlex.quote(message)}",
            timeout=15,
        )

    probe = shlex.quote("I-relay-probe tool relay:probe")
    valid = shlex.quote("C-Fixture-1 ci item:c-fixture-1")
    messages = "/var/lib/errorflow-alert/messages"
    sender = "errorflow-alert-send.service"
    database = "/var/lib/errorflow-alert/relay.sqlite3"
    with subtest("missing and malformed credentials defer without restarting or admitting requests"):
        for credential_is_missing in (True, False):
            if not credential_is_missing:
                choir.succeed("umask 377; printf 'invalid\\n' > /run/relay-test-credential")
                choir.succeed(f"systemctl restart {sender}")
            for request in (probe, valid, probe):
                code, output = choir.execute(f"{ssh()} -T {target} {request}")
                assert code == 75 and output.strip() == "errorflow alert temporarily unavailable", (code, output)
            choir.wait_for_unit(sender)
            assert choir.succeed(f"systemctl show -p NRestarts --value {sender}").strip() == "0"
        choir.succeed(f"test ! -e {messages}; " + "${pkgs.python3}/bin/python3 -c " + shlex.quote(
            f"import sqlite3; db = sqlite3.connect({database!r}); "
            "assert db.execute('SELECT count(*) FROM reservations').fetchone() == (0,); "
            "assert db.execute('SELECT count(*) FROM items').fetchone() == (0,)"
        ))
        choir.succeed(f"rm /run/relay-test-credential; {credential}")
        code, _ = choir.execute(f"{ssh()} -T {target} {probe}")
        assert code == 75, code
        choir.succeed(f"systemctl restart {sender}")

    with subtest("PAM accepts the gate and allowed exec reaches the sender"):
        assert choir.succeed(f"{ssh()} -T {target} {probe}").strip() == "errorflow alert ok"
        choir.succeed(f"test ! -e {messages}")
        assert choir.succeed(f"{ssh()} -T {target} {valid}").strip() == "errorflow alert ok"
        assert choir.succeed(f"cat {messages}").strip() == (
            "errorflow URGENT C-Fixture-1 (ci, item:c-fixture-1). "
            "Details on the Mac in errorflow/out/URGENT-C-Fixture-1.md."
        )

    with subtest("shell, arbitrary command, PTY, forwarding and SFTP are refused"):
        for command in ("", shlex.quote("printf fixture")):
            code, output = choir.execute(f"{ssh()} -T {target} {command} 2>&1")
            assert code == 2 and "errorflow alert rejected" in output, output
        # -n redirects channel input, but -tt can still set raw mode on stdin.
        code, output = choir.execute(f"{ssh()} -tt {target} {probe} </dev/null 2>&1", timeout=15)
        # OpenSSH reports the server's CHANNEL_FAILURE reply to the PTY request.
        assert code == 255 and "PTY allocation request failed on channel 0" in output, (code, output)
        code, output = choir.execute(
            f"timeout 5 {ssh()} -oExitOnForwardFailure=yes -R 0:127.0.0.1:22 -N {target} 2>&1"
        )
        assert code == 255 and "remote port forwarding failed" in output, output
        choir.fail(
            f"sftp -b /dev/null -P 2223 {options} -oUserKnownHostsFile=/tmp/pins "
            f"-oBindAddress=100.64.0.9 {target}"
        )

    with subtest("wrong source and host pin are refused"):
        for command in (ssh(source="100.64.0.10"), ssh(pin="/tmp/wrong-pin")):
            code, _ = choir.execute(f"{command} -T {target} {probe}")
            assert code == 255, command

    with subtest("OpenSSH DenyUsers rejects the relay on port 22"):
        cursor = sshd_cursor()
        code, output = choir.execute(f"{ssh(port=22)} -T {target} {probe} 2>&1")
        assert code == 255, output
        denial = "User errorflow-alert from 100.64.0.9 not allowed because listed in DenyUsers"
        wait_for_sshd_log(cursor, denial)
        choir.succeed(f"test $(wc -l < {messages}) -eq 1")

    with subtest("the owner and relay keys are confined to their own SSH listeners"):
        cursor = sshd_cursor()
        code, output = choir.execute(f"{ssh(port=2222)} -T {target} {probe} 2>&1")
        assert code == 255, output
        denial = "User errorflow-alert from 100.64.0.9 not allowed because not listed in AllowUsers"
        wait_for_sshd_log(cursor, denial)
        owner = ssh().replace("/tmp/relay-key", "/tmp/owner-key")
        code, _ = choir.execute(f"{owner} -T alexandru@127.0.0.1 id -un")
        assert code == 255, code

    relay_listener = "ss -Hltn 'sport = :2223'"

    def tcp_connect(peer, address):
        return f"ip netns exec {peer} timeout 3 bash -c '</dev/tcp/{address}/2223'"

    with subtest("the relay binds only loopback and tailnet addresses and the firewall restricts ingress"):
        choir.succeed("ip netns add public-peer")
        try:
            choir.succeed("""
                set -e
                ip link add relay-public type veth peer name public-peer netns public-peer
                ip addr add 192.0.2.1/30 dev relay-public
                ip link set relay-public up
                ip -n public-peer addr add 192.0.2.2/30 dev public-peer
                ip -n public-peer link set public-peer up
                ip -n public-peer route add 100.64.0.1/32 via 192.0.2.1
                ip -n relay-peer route add 192.0.2.1/32 via 100.64.0.1
            """)
            listeners = choir.succeed(f"{relay_listener} | awk '{{print $4}}'").splitlines()
            assert sorted(listeners) == sorted([
                "127.0.0.1:2223", "[::1]:2223", "100.64.0.1:2223", "[fd7a:115c:a1e0::1]:2223",
            ]), listeners
            choir.fail(tcp_connect("public-peer", "192.0.2.1"))
            choir.fail(tcp_connect("public-peer", "100.64.0.1"))
            choir.fail(tcp_connect("relay-peer", "192.0.2.1"))
            choir.succeed(tcp_connect("relay-peer", "100.64.0.1"))
            choir.succeed(tcp_connect("relay-peer", "fd7a:115c:a1e0::1"))
        finally:
            choir.succeed("ip netns del public-peer")

    with subtest("stopping the firewall stops the relay sshd and removes its listeners"):
        choir.succeed("systemctl is-active --quiet firewall.service")
        choir.succeed("systemctl stop firewall.service")
        choir.fail("systemctl is-active --quiet errorflow-alert-sshd.service")
        assert not choir.succeed(relay_listener).strip()
        choir.fail(tcp_connect("relay-peer", "100.64.0.1"))
        choir.succeed("systemctl start errorflow-alert-sshd.service")
        choir.succeed("systemctl is-active --quiet firewall.service")
        choir.wait_until_succeeds(tcp_connect("relay-peer", "100.64.0.1"), timeout=15)

    # Exercise load on the relay before deliberately failing its startup.
    with subtest("a capped relay cgroup leaves owner logins available during reconnects"):
        choir.succeed("${fixturePython}/bin/python3 ${./fixtures/errorflow-alert-ssh.py}", timeout=135)

    with subtest("the relay pre-start checks effective limits in its own cgroup"):
        unit = "errorflow-alert-sshd.service"
        group = choir.succeed(f"systemctl show -p ControlGroup --value {unit}").strip()
        assert group == f"/system.slice/{unit}", group
        cgroup = f"/sys/fs/cgroup{group}"
        assert choir.succeed(f"cat {cgroup}/memory.swap.max").strip() == "0"
        dropin_dir = f"/run/systemd/system/{unit}.d"
        dropin = f"{dropin_dir}/90-test-cgroup-limit.conf"
        choir.succeed(f"mkdir -p {dropin_dir}")
        for prop, limit, expected in (
            ("TasksMax", "pids.max", "32"),
            ("MemoryMax", "memory.max", "134217728"),
            ("MemorySwapMax", "memory.swap.max", "0"),
        ):
            try:
                choir.succeed(f"printf '[Service]\\n{prop}=infinity\\n' > {dropin} && systemctl daemon-reload")
                choir.fail(f"systemctl restart {unit}")
                assert not choir.succeed(relay_listener).strip()
                diagnostic = shlex.quote(f"expected {limit}={expected} in {cgroup}, got max")
                choir.wait_until_succeeds(f"journalctl -b -u {unit} -o cat --no-pager | grep -F {diagnostic}", timeout=15)
            finally:
                choir.succeed(f"rm -f {dropin} && systemctl daemon-reload")
                choir.succeed(f"systemctl reset-failed {unit}")
                choir.succeed(f"systemctl stop {unit}")
                choir.succeed(f"systemctl start {unit}")
            assert choir.succeed(f"cat {cgroup}/{limit}").strip() == expected
            choir.wait_until_succeeds(tcp_connect("relay-peer", "100.64.0.1"), timeout=15)

    with subtest("the timer checks persisted overflow without another client"):
        choir.succeed(
            "${pkgs.python3}/bin/python3 -c "
            + shlex.quote(
                "import sqlite3; db = sqlite3.connect('/var/lib/errorflow-alert/relay.sqlite3'); "
                "db.execute('UPDATE overflow SET pending = 2'); db.commit()"
            )
        )
        choir.wait_until_succeeds(f"grep -Fx 'errorflow URGENT: 2 more items rate-limited' {messages}")
        choir.succeed(f"test $(wc -l < {messages}) -eq 2")

    with subtest("failed ledger initialization blocks the listener and both consumers"):
        ledger = "/var/lib/errorflow-alert"
        init = "errorflow-alert-ledger.service"
        choir.wait_for_unit("errorflow-alert-send.service")
        choir.succeed("systemctl stop errorflow-alert-overflow.timer errorflow-alert-overflow.service")
        choir.succeed(f"cp -p {ledger}/relay.sqlite3 /tmp/relay.sqlite3.good")
        choir.succeed(f"printf 'corrupt ledger' > {ledger}/relay.sqlite3")
        choir.fail(f"systemctl restart {init}")
        assert choir.succeed(f"systemctl show -p ExecMainStatus --value {init}").strip() == "75"
        choir.fail("systemctl is-active --quiet errorflow-alert.socket errorflow-alert-send.service")
        choir.succeed("test ! -e /run/errorflow-alert.sock")
        code, output = choir.execute(f"{ssh()} -T {target} {probe}")
        assert code == 75 and output.strip() == "errorflow alert temporarily unavailable", (code, output)

        for unit in ("errorflow-alert-send.service", "errorflow-alert-overflow.service"):
            code, output = choir.execute(f"systemctl start {unit} 2>&1")
            assert code != 0 and "dependency job" in output.lower(), (code, output)

        choir.succeed(f"mv /tmp/relay.sqlite3.good {ledger}/relay.sqlite3 && rm {ledger}/recovery-required")
        choir.succeed(f"systemctl restart {init}")
        choir.wait_for_unit("errorflow-alert.socket")
        assert choir.succeed(f"{ssh()} -T {target} {probe}").strip() == "errorflow alert ok"
  '';
}
