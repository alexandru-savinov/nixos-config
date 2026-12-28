# Game releases in a real system: units, timer, start limit, power loss, full disk and system
# rollbacks. Only tailscale is a stand-in; it keeps its mapping on disk, as tailscaled does.
# Every case names the exact game that must be served.
{ pkgs }:

let
  games = pkgs.lib.genAttrs [ "a" "b" "c" ] (n: rec {
    text = "game ${n}\n";
    sha = builtins.hashString "sha256" text;
    length = builtins.stringLength text;
  });
  fakeTailscale = pkgs.writeShellScriptBin "tailscale" ''
    export PATH=${pkgs.lib.makeBinPath [ pkgs.coreutils pkgs.jq ]}
    s=/var/lib/fake-tailscale
    case "$*" in
      "status --json --peers=false") echo '{"BackendState":"Running","CurrentTailnet":{"MagicDNSSuffix":"example.ts.net"}}' ;;
      "serve status --json")
        if [ -e $s/mapping ]; then
          jq -cn --arg p "$(cat $s/mapping)" '{Services: {"svc:game": {TCP: {"443": {HTTPS: true}}, Web: {"game.example.ts.net:443": {Handlers: {"/": {Path: $p}}}}}}}'
        else echo '{}'; fi ;;
      "serve clear svc:game") rm -f $s/mapping ;;
      "serve --service=svc:game --https=443 --yes "*)
        f=''${*: -1}
        [ ! -e $s/slow ] || sleep 8
        if [ -e $s/refuse ] && [ "$f" = "$(cat $s/refuse)" ]; then exit 1; fi
        printf '%s' "$f" > $s/mapping
        echo "$f" >> $s/history ;;
      *) exit 9 ;;
    esac
  '';
in
pkgs.testers.runNixOSTest {
  name = "svc-game-pin";
  # A hang must fail with its log, not run on until the runner is lost.
  globalTimeout = 1200;
  nodes.choir = { lib, pkgs, ... }: {
    imports = [ ../hosts/sancta-choir/svc-game.nix ];
    system.stateVersion = "25.11";
    virtualisation.memorySize = 1024;
    environment.systemPackages = [ pkgs.jq ];
    systemd.tmpfiles.rules = [ "d /var/lib/fake-tailscale 0700 root root -" ];
    systemd.services.tailscaled = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = "${pkgs.coreutils}/bin/true"; };
    };
    systemd.services."test-alert@" = {
      scriptArgs = "%i";
      script = ''echo "$1" >> /var/lib/alerts'';
      serviceConfig.Type = "oneshot";
    };
    sancta.svcGame = {
      enable = lib.mkDefault true;
      tailscalePackage = fakeTailscale;
      onFailureUnit = "test-alert@%N.service";
    };
    # module-eval holds the real 15 minutes; one minute here keeps the test short.
    sancta.svcGame.confirmSeconds = 60;

    # Another generation that also has the command.
    specialisation.other.configuration = {
      environment.etc."other-generation".text = "yes";
    };
    # A generation from before the command: game A is built into its unit.
    specialisation.before.configuration = {
      sancta.svcGame.enable = false;
      systemd.timers.svc-game-pin-revert = lib.mkForce { enable = false; };
      systemd.services.svc-game = {
        wantedBy = [ "multi-user.target" ];
        after = [ "tailscaled.service" ];
        environment = { SVC = "svc:game"; DIR = "/var/lib/svc-game"; SHA = games.a.sha; LEN = toString games.a.length; };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${fakeTailscale}/bin/tailscale serve --service=svc:game --https=443 --yes /var/lib/svc-game/${games.a.sha}.html";
          ExecStop = "${fakeTailscale}/bin/tailscale serve clear svc:game";
        };
      };
    };
  };

  testScript = ''
    import json

    games = json.loads(r'${builtins.toJSON games}')
    PIN = "/var/lib/svc-game-pin"
    FAKE = "/var/lib/fake-tailscale"

    def served():
        path = choir.succeed(f"cat {FAKE}/mapping 2>/dev/null || true").strip()
        if not path:
            return "nothing"
        sha = choir.succeed(f"sha256sum {path}").split()[0]
        return next((n for n, g in games.items() if g["sha"] == sha), sha)

    def pinned():
        sha = json.loads(choir.succeed(f"cat {PIN}/current.json"))["sha256"]
        return next((n for n, g in games.items() if g["sha"] == sha), sha)

    def expect(name, unconfirmed=False):
        assert (served(), pinned()) == (name, name), f"served {served()}, pinned {pinned()}, want {name}"
        choir.succeed("systemctl is-active svc-game.service")
        choir.succeed(f"test {'-e' if unconfirmed else '! -e'} {PIN}/unconfirmed.json")

    def record(name):
        return json.dumps({"game_commit": "c" * 40, "record_commit": "d" * 40, "sha256": games[name]["sha"],
                           "length": games[name]["length"], "reviewer": "release review", "verdict": "GO"})

    def release(name):
        return f"echo '{record(name)}' | svc-game-pin set"

    def last_result():
        return json.loads(choir.succeed(f"tail -n 1 {PIN}/log.jsonl"))["result"]

    def switch(generation):
        path = "/run/booted-system" + (f"/specialisation/{generation}" if generation else "")
        choir.succeed(f"{path}/bin/switch-to-configuration test >&2")

    def power_loss():
        choir.crash()
        choir.start()
        choir.wait_for_unit("multi-user.target")

    def wait_reverted(name):
        choir.wait_until_succeeds(f"test ! -e {PIN}/unconfirmed.json", timeout=150)
        expect(name)

    choir.start()
    choir.wait_for_unit("multi-user.target")

    with subtest("no pin file: nothing is served and the alert fires"):
        choir.wait_until_succeeds("grep -qx svc-game /var/lib/alerts")
        assert served() == "nothing"
        for g in games.values():
            choir.succeed(f"printf '%s' '{g['text']}' > /var/lib/svc-game/{g['sha']}.html",
                          f"chmod 0400 /var/lib/svc-game/{g['sha']}.html")
        # Game b is left unsynced on purpose: `set` must do that, and the first power loss proves it.
        choir.succeed(f"sync /var/lib/svc-game/{games['a']['sha']}.html /var/lib/svc-game/{games['c']['sha']}.html")

    with subtest("a wrong first pin: nothing is served"):
        choir.succeed(f"umask 077; echo '{{\"sha256\":\"{games['a']['sha']}\",\"length\":999}}' > {PIN}/current.json; chmod 0400 {PIN}/current.json")
        choir.succeed("systemctl reset-failed svc-game")
        choir.fail("systemctl restart svc-game")
        assert served() == "nothing"
        choir.succeed(f"rm -f {PIN}/current.json")

    with subtest("the first installation, from the generation with a built-in pin"):
        switch("before")
        assert served() == "a"
        choir.succeed("bash ${../scripts/svc-game-first-pin.sh} >&2")
        choir.succeed(f"head -n 1 {PIN}/log.jsonl | grep -q 'matches the running system'")
        switch(None)
        expect("a")

    with subtest("a release touches the game only"):
        # A restart gives a unit a new invocation; a stop leaves it inactive or failed. Units are
        # asked for by name both times: one that is only reloading is missing from an "active" list.
        def units(names):
            out = choir.succeed(f"systemctl show -p Id -p InvocationID -p ActiveState {' '.join(names)}")
            blocks = [dict(l.split("=", 1) for l in b.splitlines()) for b in out.strip().split("\n\n")]
            return {b["Id"]: (b["InvocationID"], b["ActiveState"]) for b in blocks}
        names = choir.succeed("systemctl list-units --type=service --state=active --plain --no-legend | cut -d' ' -f1").split()
        before, system = units(names), choir.succeed("readlink -f /run/current-system")
        choir.succeed(release("b"))
        expect("b", unconfirmed=True)
        after = units(names)
        changed = {u: (before[u], after[u]) for u in before
                   if after[u][0] != before[u][0] or after[u][1] in ("inactive", "failed", "deactivating")}
        assert set(changed) == {"svc-game.service"}, f"changed: {changed}"
        assert choir.succeed("readlink -f /run/current-system") == system
        choir.fail(release("c"))
        choir.succeed("svc-game-pin confirm")
        expect("b")
        choir.succeed("test $(stat -c %a /var/lib/svc-game-pin/log.jsonl) = 600")
        choir.succeed("journalctl -t svc-game-pin -o cat | grep -q confirmed")

    with subtest("the command takes one known word"):
        for args in ["", "revert", "boot", "set /etc/passwd", "--force"]:
            choir.fail(f"svc-game-pin {args} < /dev/null")
        expect("b")

    with subtest("a confirmed release survives power loss, and the late timer does nothing"):
        power_loss()
        expect("b")

    with subtest("not confirmed: the timer brings back exactly the previous game"):
        # Used up by earlier failures, the unit that goes back must still start. Only failed runs
        # count: systemd forgets a unit that ended well.
        choir.succeed(f"umask 077; echo damaged > {PIN}/unconfirmed.json; chmod 0400 {PIN}/unconfirmed.json")
        choir.succeed("for i in 1 2 3 4 5 6; do ! systemctl start svc-game-pin-revert || exit 1; done")
        choir.succeed(f"rm {PIN}/unconfirmed.json")
        # Without a marker the unit has nothing to do and would end well: only the limit refuses it now.
        choir.fail("systemctl start svc-game-pin-revert")
        choir.succeed("journalctl -b -u svc-game-pin-revert | grep -q 'repeated too quickly'")
        choir.succeed(release("c"))
        expect("c", unconfirmed=True)
        wait_reverted("b")
        assert last_result() == "reverted"
        # The way back is still the confirmed version before it.
        assert games["a"]["sha"] in choir.succeed(f"cat {PIN}/previous.json")

    with subtest("power loss before confirm"):
        choir.succeed(release("c"))
        choir.succeed(f"wc -l < {FAKE}/history > /var/lib/history-lines; sync")
        power_loss()
        expect("b")
        served_since = choir.succeed(f"tail -n +$(($(cat /var/lib/history-lines) + 1)) {FAKE}/history")
        assert games["c"]["sha"] not in served_since, "the unconfirmed game was served after the reboot"

    with subtest("a release that does not start goes back at once"):
        choir.succeed(f"printf /var/lib/svc-game/{games['c']['sha']}.html > {FAKE}/refuse")
        choir.fail(release("c"))
        expect("b")
        choir.succeed(f"rm {FAKE}/refuse")

    with subtest("set is killed in the middle"):
        choir.succeed(f"touch {FAKE}/slow", f"echo '{record('c')}' > /root/record.json")
        choir.succeed("systemd-run --unit=release-c -p StandardInput=file:/root/record.json /run/current-system/sw/bin/svc-game-pin set")
        choir.wait_until_succeeds(f"grep -q {games['c']['sha']} {PIN}/current.json")
        choir.succeed("systemctl kill -s KILL release-c")
        choir.succeed(f"rm {FAKE}/slow")
        wait_reverted("b")

    with subtest("going back works after the unit has used up its 5 starts an hour"):
        choir.succeed(release("c"))
        choir.fail("for i in 1 2 3 4 5 6; do systemctl restart svc-game || exit 1; done")
        choir.fail("systemctl restart svc-game")
        choir.succeed("svc-game-pin rollback")
        expect("b")

    with subtest("system rollback to a generation with the command"):
        choir.succeed(release("c"))
        switch("other")
        choir.succeed("test -e /etc/other-generation")
        wait_reverted("b")
        switch(None)
        expect("b")

    with subtest("system rollback to a generation from before the command"):
        choir.succeed(release("c"))
        switch("before")
        assert served() == "a", served()
        choir.succeed(f"wc -l < {FAKE}/history > /var/lib/history-lines")
        switch(None)
        expect("b")
        served_since = choir.succeed(f"tail -n +$(($(cat /var/lib/history-lines) + 1)) {FAKE}/history")
        assert games["c"]["sha"] not in served_since, "the unconfirmed game was served after the installation"

    with subtest("a system installation is waiting for its commit"):
        choir.succeed("touch /root/deployx-pending")
        choir.fail(release("c"))
        choir.succeed("rm /root/deployx-pending")
        expect("b")

    with subtest("rollback after confirm"):
        # Twice: after the first round two files in the pin folder are one, and nothing may trip on it.
        for _ in range(2):
            choir.succeed(release("c"), "svc-game-pin confirm", "svc-game-pin rollback")
            expect("b")

    with subtest("full disk: no release starts, and going back still works"):
        choir.succeed(f"mkdir -m 0700 /root/keep && cp -p {PIN}/current.json /root/keep/",
                      f"mount -t tmpfs -o size=64k,mode=0700 tmpfs {PIN}", f"cp -p /root/keep/current.json {PIN}/")
        choir.succeed(release("c"))
        choir.execute(f"dd if=/dev/zero of={PIN}/fill bs=1k count=100")
        choir.fail(f"echo x > {PIN}/probe && test -s {PIN}/probe")
        choir.succeed("svc-game-pin rollback")
        expect("b")
        choir.execute(f"dd if=/dev/zero of={PIN}/fill bs=1k count=100")
        choir.fail(release("c"))
        expect("b")
  '';
}
