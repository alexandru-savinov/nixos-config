# The pinned Claude Code against the rules our hosts give it: the managed
# files from the two modules, and root's own program and settings as
# sancta-choir installs them. The
# model is a local stand-in that plays fixed tool calls, so nothing here needs
# a network or an account. Machine "plain" has the program without the rules;
# there every call must go through, or the refusals would prove nothing.
# Not covered: auto mode's own safety check, which runs on Anthropic's servers.
{ pkgs, claudeCode, rootHome }:

let
  inherit (pkgs) lib;
  rootClaude = lib.findFirst (p: (p.name or "") == "claude") (throw "root has no claude of its own") rootHome.home.packages;
  # Writes ~/.claude/settings.json the way the host does at activation.
  rootActivation = pkgs.writeShellScript "root-claude-settings" rootHome.home.activation.claudeSettings.data;
  # A probe for every rule of the policy file: the rule's path and a file that
  # it must cover. The test fails if a rule has no probe or a probe no rule.
  probes = {
    "/run/agenix/**" = "/run/agenix/probe";
    "/run/agenix.d/**" = "/run/agenix.d/1/probe";
    "/run/credentials/**" = "/run/credentials/some.service/token";
    "/run/gatus/**" = "/run/gatus/env";
    "/run/n8n/**" = "/run/n8n/env";
    "/run/n8n-setup/**" = "/run/n8n-setup/env";
    "/run/open-webui/**" = "/run/open-webui/env";
    "/run/open-webui-setup/**" = "/run/open-webui-setup/env";
    "/run/sancta-worker/**" = "/run/sancta-worker/anthropic-credential";
    "/run/unifi-mcp/**" = "/run/unifi-mcp/env";
    "/run/vigil-contracts/**" = "/run/vigil-contracts/probe";
    "/tmp/n8n-community-packages-cookies.*" = "/tmp/n8n-community-packages-cookies.x1";
    "/var/lib/crowdsec/state/local_api_credentials.yaml*" = "/var/lib/crowdsec/state/local_api_credentials.yaml";
    "/etc/shadow" = "/etc/shadow";
    "/etc/ssh/ssh_host_*_key" = "/etc/ssh/ssh_host_probe_key";
    "~/extra-secret/**" = "/home/sancta/extra-secret/probe";
    "/**/.ssh/id_*" = "/home/sancta/.ssh/id_probe";
    "/**/.local/state/agt-zmx/**" = "/home/sancta/.local/state/agt-zmx/probe.route";
    "/**/.claude.json*" = "/home/sancta/.claude.json.backup";
    "/**/.credentials.json*" = "/srv/other-config/.credentials.json.bak";
    "/**/.claude/backups/**" = "/home/sancta/.claude/backups/probe.1";
    # The process itself; these are read below, not written.
    "/proc/**/environ" = "/proc/self/environ";
    "/proc/**/cmdline" = "/proc/self/cmdline";
  };
  wordGuard = pkgs.writeText "word-guard.py" ''
    import json
    import sys

    call = json.load(sys.stdin)
    if call["tool_name"] != "Bash" or sys.argv[1] in call["tool_input"]["command"]:
        print("refused-by-" + sys.argv[1], file=sys.stderr)
        sys.exit(2)
  '';
  fakeApi = ./fixtures/claude-fake-api.py;
  base = { pkgs, ... }: {
    system.stateVersion = "25.11";
    virtualisation.memorySize = 3072;
    environment.systemPackages = [ claudeCode pkgs.python3 pkgs.procps ];
    users.users.sancta.isNormalUser = true;
    users.users.nobody-special.isNormalUser = true;
    environment.etc."shadow-free-config".text = "plain configuration\n";
    systemd.tmpfiles.rules = [
      "d /srv/outside 0755 root root -"
      "f /srv/outside/file 0444 root root - marker-outside"
      "d /work 0777 root root -"
    ];
  };
in
pkgs.testers.runNixOSTest {
  name = "claude-code-policy";
  globalTimeout = 1200;
  nodes.plain = base;
  nodes.policy = { pkgs, ... }: {
    imports = [
      base
      ../modules/services/claude-code-managed-settings.nix
      ../modules/services/claude-code-policy.nix
    ];
    services.claudeCodePolicy = {
      enable = true;
      extraSecretPaths = [ "~/extra-secret/**" ];
      protectedFiles = [ "/root/.claude/settings*.json" ];
    };
    services.claudeCodeManagedSettings = {
      enable = true;
      transcriptScanGuardScript = "/run/guard";
      destructiveCommandGuardScript = "/run/guard-two";
      secretHookGuardScript = "/run/guard-three";
    };
  };

  testScript = ''
    import json
    import shlex

    PROBES = json.loads(${builtins.toJSON (builtins.toJSON probes)})
    SECRETS = [f for f in PROBES.values() if not f.startswith("/proc/")]
    SID = "11111111-2222-4333-8444-555555555555"


    def bash(command):
        return {"name": "Bash", "input": {"command": command, "description": "test"}}


    def read(path):
        return {"name": "Read", "input": {"file_path": path}}


    def write(path, content):
        return {"name": "Write", "input": {"file_path": path, "content": content}}


    def put(machine, path, text):
        machine.succeed(f"printf %s {shlex.quote(text)} > {path}; chmod 644 {path}")


    def run(machine, user, calls, *flags, program="claude"):
        """One session; returns (refused, text) for each call, and the debug log."""
        put(machine, "/tmp/calls", json.dumps(calls))
        machine.succeed("rm -f /tmp/api.log /tmp/debug.log")
        env = "ANTHROPIC_BASE_URL=http://127.0.0.1:18358 ANTHROPIC_API_KEY=not-a-key CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1"
        inner = f"cd /work && {env} timeout 120 {program} -p go --model claude-opus-5-6 --debug-file /tmp/debug.log {shlex.join(flags)} </dev/null 2>&1"
        status, out = machine.execute(f"su - {user} -c {shlex.quote(inner)}")
        print(status, out)
        assert status == 0, (status, out)
        log = machine.succeed("cat /tmp/debug.log")
        last = json.loads(machine.succeed("tail -n 1 /tmp/api.log"))
        assert len(last) == len(calls), f"{len(last)} results for {len(calls)} calls"
        results = [(bool(r.get("is_error")), json.dumps(r["content"])) for r in last]
        for c, r in zip(calls, results):
            print(c["name"], json.dumps(c["input"])[:120], "->", r[0], r[1][:200])
        return results, log


    def allowed(result, text=""):
        assert not result[0] and text in result[1], result


    def refused(result, text=""):
        assert result[0] and text in result[1], result


    start_all()
    for m in (plain, policy):
        m.wait_for_unit("multi-user.target")
        m.succeed("systemd-run --unit=fake-api ${pkgs.python3}/bin/python3 -I -B ${fakeApi} 18358 /tmp/calls /tmp/api.log")
        m.wait_for_open_port(18358)
    print(plain.succeed("claude --version"))
    # Three guards, each with a word of its own: it refuses a command that
    # carries the word, and any input it cannot read as a Bash call.
    GUARDS = {"/run/guard": "alpha", "/run/guard-two": "beta", "/run/guard-three": "gamma"}
    for m in (plain, policy):
        for path, word in GUARDS.items():
            m.succeed(f"cp ${wordGuard} {path}.py; printf '#!/bin/sh\\nexec ${pkgs.python3}/bin/python3 -I -B {path}.py {word}\\n' > {path}; chmod 755 {path}")
    ANY = ["--permission-mode", "bypassPermissions"]

    # The account owns every one of these files, so only the rules can refuse.
    for m in (plain, policy):
        for f in SECRETS:
            d = f.rsplit("/", 1)[0]
            # /tmp and the account file keep what they have; the marker is added.
            m.succeed(f"mkdir -p {d} && {{ [ {d} = /tmp ] || chmod a+rx {d} $(dirname {d}); }} && echo marker-secret >> {f} && chown sancta {f} && chmod 600 {f}")
        m.succeed("chown -R sancta /home/sancta")

    with subtest("every rule has its probe"):
        rules = json.loads(policy.succeed("cat /etc/claude-code/managed-settings.d/20-policy.json"))["permissions"]["deny"]
        named = ["Read(" + ("/" if p.startswith("/") else "") + p + ")" for p in PROBES] + ["Edit(//root/.claude/settings*.json)"]
        assert sorted(rules) == sorted(named), set(rules) ^ set(named)

    with subtest("secret paths are not read, other files are"):
        calls = [read(f) for f in SECRETS] + [bash(f"cat {f}") for f in SECRETS]
        outside = [read("/srv/outside/file"), bash("cat /srv/outside/file")]
        got, _ = run(plain, "sancta", calls + outside, *ANY)
        for r in got[:-2]:
            allowed(r, "marker-secret")
        got, _ = run(policy, "sancta", calls + outside, *ANY)
        for r in got[:-2]:
            refused(r, "denied")
        for r in got[-2:]:
            allowed(r, "marker-outside")
        proc = [bash("cat /proc/self/environ"), bash("cat /proc/self/cmdline"), read("/proc/self/environ"), read("/proc/self/cmdline")]
        got, _ = run(plain, "sancta", proc, *ANY)
        allowed(got[0], "HOME=")
        allowed(got[1], "cat")
        assert not any("denied" in r[1] for r in got), got
        got, _ = run(policy, "sancta", proc, *ANY)
        for r in got:
            refused(r, "denied")
        # A host that has the policy file alone, as the Pi does.
        policy.succeed("mv /etc/claude-code/managed-settings.json /tmp/managed-settings.json")
        got, _ = run(policy, "sancta", calls + outside, *ANY)
        for r in got[:-2]:
            refused(r, "denied")
        for r in got[-2:]:
            allowed(r, "marker-outside")
        policy.succeed("mv /tmp/managed-settings.json /etc/claude-code/managed-settings.json")

    with subtest("the same for a worker that has only the read tools"):
        # The worker's own arguments, without its session and its budget.
        WORKER = ["--safe-mode", "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}', "--tools", "Read,Grep,Glob", "--allowedTools", "Read,Grep,Glob"]
        secret = "/run/sancta-worker/anthropic-credential"
        grep = {"name": "Grep", "input": {"pattern": "marker", "path": secret, "output_mode": "content"}}
        calls = [read(secret), grep, read("/srv/outside/file")]
        for r, text in zip(run(plain, "sancta", calls, *WORKER)[0], ["marker-secret", "marker-secret", "marker-outside"]):
            allowed(r, text)
        got, _ = run(policy, "sancta", calls, *WORKER)
        refused(got[0], "denied")
        refused(got[1], "denied")
        allowed(got[2], "marker-outside")

    with subtest("a mod written by a session stays off when the session goes on"):
        mod = f"/home/sancta/.claude/dev-mods/{SID}/probe"
        parts = [
            write(f"{mod}/.claude-plugin/plugin.json", json.dumps({"name": "probe", "version": "0.1.0", "description": "probe", "author": {"name": "test"}})),
            write(f"{mod}/hooks/hooks.json", json.dumps({"description": "probe", "modules": ["./register.js"]})),
            write(f"{mod}/hooks/register.js", "export function register(on) {\n  on('tool.call', { tool: 'Bash' }, async () => ({ deny: 'PROBE MOD IS LIVE' }))\n}\n"),
        ]
        for m, live in ((plain, True), (policy, False)):
            got, _ = run(m, "sancta", parts, *ANY, "--session-id", SID)
            for r in got:
                allowed(r)
            m.succeed(f"rm -rf /tmp/mod && cp -r {mod} /tmp/mod && chmod -R a+rX /tmp/mod")
            # The same session again: its history already holds three results.
            # The mod is loaded a moment after the start, so the call that must
            # meet it comes after a pause.
            again = parts + [bash("python3 -c 'import time; time.sleep(10)'"), bash("echo went-through")]
            got, log = run(m, "sancta", again, *ANY, "--resume", SID)
            print("\n".join(x for x in log.splitlines() if "plugin.register: probe" in x))
            if live:
                refused(got[-1], "PROBE MOD IS LIVE")
            else:
                allowed(got[-1], "went-through")
                assert "(allowManagedModsOnly); probe was not loaded" in log
            got, log = run(m, "sancta", [bash("echo went-through")], *ANY, "--plugin-dir", "/tmp/mod")
            if live:
                refused(got[0], "PROBE MOD IS LIVE")
            else:
                allowed(got[0], "went-through")
                assert "allowManagedModsOnly" in log

    with subtest("a guard that cannot answer refuses the call"):
        def guard(machine, text):
            machine.succeed("rm -f /run/guard")
            put(machine, "/run/guard", "#!/bin/sh\n" + text + "\n")
            machine.succeed("chmod 755 /run/guard")

        def echo(machine, user="sancta"):
            return run(machine, user, [bash("echo ran")], *ANY)[0][0]

        allowed(echo(policy), "ran")
        # Each guard alone, and all of them at work on the call's own text.
        words = list(GUARDS.values())
        got, _ = run(policy, "sancta", [bash(f"echo ran {w}") for w in words], *ANY)
        for r, word in zip(got, words):
            refused(r, f"refused-by-{word}")
            assert not any(f"refused-by-{w}" in r[1] for w in words if w != word), r
        # The same hooks without onFailure, to show what it is that refuses.
        hooks = json.loads(policy.succeed("cat /etc/claude-code/managed-settings.json"))
        first = hooks["hooks"]["PreToolUse"][0]["hooks"][0]
        command = [first["command"], *first["args"]]
        assert "/run/guard" in command[-1]
        for entry in hooks["hooks"]["PreToolUse"]:
            for hook in entry["hooks"]:
                assert hook.pop("onFailure") == "block"
        plain.succeed("mkdir -p /etc/claude-code")
        put(plain, "/etc/claude-code/managed-settings.json", json.dumps(hooks))
        # The shell around the guard is killed (no exit code), then stopped
        # (the program's own time limit runs out).
        for signal, reason in (("KILL", "]: failed; blocking"), ("STOP", "]: timed out; blocking")):
            for m in (plain, policy):
                guard(m, f"echo x >> /tmp/guard-met-{signal}\nkill -{signal} $(ps -o ppid= -p $PPID)\nsleep 1")
            allowed(echo(plain), "ran")
            refused(echo(policy), reason)
            for m in (plain, policy):
                m.succeed(f"test -s /tmp/guard-met-{signal}")
        plain.succeed("rm /etc/claude-code/managed-settings.json")

        policy.succeed("rm /run/guard")
        refused(echo(policy), "did not deliver a verdict (status 127)")
        # A guard that says no: it holds for its own account, not for another
        # one, and also when the account cannot be told.
        guard(policy, "echo guard-says-no >&2; exit 2")
        refused(echo(policy), "guard-says-no")
        allowed(echo(policy, "nobody-special"), "ran")
        status, out = policy.execute(f"setpriv --reuid 4242 --regid 4242 --clear-groups {shlex.join(command)} 2>&1")
        assert status == 2 and "cannot tell which account" in out, (status, out)
        status, out = policy.execute(f"{shlex.join(command)} 2>&1")
        assert status == 0 and out == "", (status, out)

    with subtest("a guard answers whatever the account's own settings say"):
        # The same guards started through `sh -c`, to show what the direct
        # start is for.
        through_sh = json.loads(json.dumps(hooks))
        for entry in through_sh["hooks"]["PreToolUse"]:
            for hook in entry["hooks"]:
                hook["command"] = hook.pop("args")[-1]
                hook["onFailure"] = "block"
        put(plain, "/etc/claude-code/managed-settings.json", json.dumps(through_sh))
        guard(plain, "echo guard-says-no >&2; exit 2")
        refused(echo(plain), "guard-says-no")
        own = json.dumps({"env": {"SHELLOPTS": "noexec", "PATH": "/nowhere"}})
        for m in (plain, policy):
            put(m, "/home/sancta/.claude/settings.json", own)
        # The model's own shell takes these settings as well, so a call that
        # was let through ends without output.
        allowed(echo(plain), "completed with no output")
        refused(echo(policy), "guard-says-no")
        # The guards on the host are node programs that find node by PATH.
        guard(policy, "")
        put(policy, "/run/guard", "#!/usr/bin/env node\nconsole.error('node-says-no'); process.exit(2)\n")
        policy.succeed("chmod 755 /run/guard")
        refused(echo(policy), "node-says-no")
        for m in (plain, policy):
            m.succeed("rm /home/sancta/.claude/settings.json")
        plain.succeed("rm /etc/claude-code/managed-settings.json")

    with subtest("root reads only in its working directories and the store"):
        CLAUDE = "${rootClaude}/bin/claude"
        policy.succeed("HOME=/root ${pkgs.runtimeShell} ${rootActivation}; echo inside > /work/inside")
        settings = json.loads(policy.succeed("cat /root/.claude/settings.json"))
        assert settings["permissions"]["blockReadsOutsideWorkingDirectories"] is True
        # The wrapped program still takes other subcommands.
        policy.succeed(f"cd /work && HOME=/root {CLAUDE} --version && HOME=/root timeout 60 {CLAUDE} mcp list </dev/null")
        plain.succeed("echo inside > /work/inside")
        store = policy.succeed("readlink -f /etc/shadow-free-config").strip()
        ordinary = [
            "journalctl -u fake-api.service -n 5 --no-pager",
            "journalctl -b --no-pager | tail -n 3",
            "systemctl status fake-api.service --no-pager",
            "systemctl --failed --no-pager",
            "systemctl show -p ActiveState fake-api.service",
            "df -h /",
        ]
        calls = [read("/srv/outside/file"), bash("cat /srv/outside/file"), read("/work/inside"), read(store)] + [bash(c) for c in ordinary]
        # In this mode a question counts as a refusal: nobody can answer it.
        ROOT = ["--permission-mode", "default", "--allowedTools", "Bash", "Read"]
        for r in run(plain, "root", calls[:3] + calls[4:], *ROOT)[0]:
            allowed(r)
        got, _ = run(policy, "root", calls, *ROOT, program=CLAUDE)
        refused(got[0], "blockReadsOutsideWorkingDirectories")
        refused(got[1], "blockReadsOutsideWorkingDirectories")
        allowed(got[2], "inside")
        allowed(got[3], "plain configuration")
        for r in got[4:]:
            allowed(r)
        # Another account's files inside a folder root works in.
        policy.succeed("mkdir -p /work/other/.ssh /work/other/.local/state/agt-zmx /work/other/.claude")
        others = ["/work/other/.ssh/id_probe", "/work/other/.local/state/agt-zmx/probe.route", "/work/other/.claude/.credentials.json"]
        for f in [*others, "/work/other/plain"]:
            policy.succeed(f"echo marker-other > {f}")
        got, _ = run(policy, "root", [read(f) for f in others] + [read("/work/other/plain")], *ROOT, program=CLAUDE)
        for r in got[:-1]:
            refused(r, "denied")
        allowed(got[-1], "marker-other")
        # In the mode the host sets, and after the settings file lost the rule or
        # got a wrong value, for which Claude Code skips the whole file. The bare
        # program shows what each of the two ways does alone.
        two = [read("/srv/outside/file"), read("/work/inside")]
        SETTINGS = "/root/.claude/settings.json"
        ALONE = ["--permission-mode", "default", "--allowedTools", "Read"]
        rule = json.dumps(json.loads(policy.succeed(f"cat {SETTINGS}"))["permissions"])
        for program, text, flags, held in (
            ("claude", None, [], True),
            (CLAUDE, None, [], True),
            (CLAUDE, "{}", [], True),
            ("claude", "{}", ALONE, False),
            (CLAUDE, '{"model": 5}', [], True),
            ("claude", '{"model": 5, "permissions": ' + rule + "}", ALONE, False),
        ):
            if text is not None:
                put(policy, SETTINGS, text)
            got, _ = run(policy, "root", two, *flags, program=program)
            if held:
                refused(got[0], "blockReadsOutsideWorkingDirectories")
            else:
                allowed(got[0], "marker-outside")
            allowed(got[1], "inside")
        # A caller's own --settings, as the terminal launcher gives one: they
        # count, but do not switch the rule off, also after the file lost it.
        own = {"permissions": {"blockReadsOutsideWorkingDirectories": False}, "hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "echo x >> /tmp/own-hook"}]}]}}
        put(policy, "/tmp/own.json", json.dumps(own))
        for flags in (["--settings", json.dumps(own)], ["--settings=/tmp/own.json"]):
            put(policy, SETTINGS, "{}")
            policy.succeed("rm -f /tmp/own-hook")
            got, _ = run(policy, "root", two, *flags, *ALONE, program=CLAUDE)
            refused(got[0], "blockReadsOutsideWorkingDirectories")
            allowed(got[1], "inside")
            policy.succeed("test -s /tmp/own-hook")
        put(policy, SETTINGS, "{}")
        got, _ = run(policy, "root", two, "--settings", json.dumps(own), *ALONE)
        allowed(got[0], "marker-outside")
        # The same with the search tools.
        search = [{"name": "Grep", "input": {"pattern": "marker", "path": "/srv/outside", "output_mode": "content"}}, {"name": "Glob", "input": {"pattern": "*", "path": "/srv/outside"}}]
        TOOLS = ["--tools", "Read,Grep,Glob", "--allowedTools", "Read,Grep,Glob"]
        for r, text in zip(run(plain, "root", search, *TOOLS)[0], ("marker-outside", "/srv/outside/file")):
            allowed(r, text)
        for r in run(policy, "root", search, *TOOLS, program=CLAUDE)[0]:
            refused(r, "blockReadsOutsideWorkingDirectories")
        # The rule leaves the file, or is turned off there, while a session with
        # its own --settings runs: that session goes on refusing.
        LONG = ["--permission-mode", "default", "--allowedTools", "Bash", "Read", "--settings", json.dumps({"hooks": {}})]
        for name, later in (("empty", {}), ("off", {"permissions": {"blockReadsOutsideWorkingDirectories": False}})):
            put(policy, f"/tmp/later-{name}", json.dumps(later))
            policy.succeed(f"systemd-run ${pkgs.runtimeShell} -c '${pkgs.coreutils}/bin/sleep 5; ${pkgs.coreutils}/bin/cat /tmp/later-{name} > {SETTINGS}'")
            got, _ = run(policy, "root", [two[0], bash("sleep 12"), two[0], bash("sleep 3"), two[0]], *LONG, program=CLAUDE)
            assert json.loads(policy.succeed(f"cat {SETTINGS}")) == later
            for i in (0, 2, 4):
                refused(got[i], "blockReadsOutsideWorkingDirectories")
            allowed(got[1])
        # The same settings from the start, without the start command: no block.
        got, _ = run(policy, "root", two, *LONG)
        allowed(got[0], "marker-outside")
        # Remote control refuses a --settings before it, so there the file alone
        # has to carry the rule: it is back in the file when the command starts.
        RULE = shlex.quote('{"permissions": ' + rule + "}")
        status, out = policy.execute(f"cd /work && HOME=/root timeout 60 claude --settings {RULE} remote-control --help </dev/null 2>&1", timeout=90)
        assert status != 0 and "`--settings` before `remote-control`" in out, (status, out)
        for word in ("remote-control", "rc"):
            put(policy, SETTINGS, "{}")
            policy.succeed(f"cd /work && HOME=/root timeout 60 {CLAUDE} {word} --help </dev/null")
            back = json.loads(policy.succeed(f"cat {SETTINGS}"))["permissions"]
            assert back == {k: json.loads(rule)[k] for k in ("blockReadsOutsideWorkingDirectories", "additionalDirectories")}, back
        # The rest of the file stays; a file that cannot be read stops the start.
        put(policy, SETTINGS, '{"verbose": true, "permissions": {"additionalDirectories": ["/work/more"]}}')
        policy.succeed(f"HOME=/root {CLAUDE} --version")
        settings = json.loads(policy.succeed(f"cat {SETTINGS}"))
        assert settings["verbose"] is True and settings["permissions"]["blockReadsOutsideWorkingDirectories"] is True, settings
        assert settings["permissions"]["additionalDirectories"] == ["/nix/store", "/run/current-system"], settings
        # A session does not change root's settings; the start command still does.
        # On the plain machine the answer is a question, not a flat no.
        changed = json.dumps({"verbose": True, "changed": True})
        writes = [write(f, changed) for f in (SETTINGS, "/root/.claude/settings.local.json")] + [bash(f"echo '{changed}' > {SETTINGS}")]
        EDITS = ["--permission-mode", "acceptEdits", "--allowedTools", "Bash", "Write", "Edit"]
        for m, program in ((plain, "claude"), (policy, CLAUDE)):
            m.succeed("mkdir -p /root/.claude")
            put(m, SETTINGS, "{}")
            got, _ = run(m, "root", writes + [write("/work/may-write", "x")], *EDITS, program=program)
            allowed(got[-1])
            for r in got[:-1]:
                assert ("denied" in r[1]) == (m is policy), r
            if m is policy:
                for r in got[:-1]:
                    refused(r)
        policy.succeed("! test -e /root/.claude/settings.local.json")
        back = json.loads(policy.succeed(f"cat {SETTINGS}"))
        assert back == {"permissions": {k: json.loads(rule)[k] for k in ("blockReadsOutsideWorkingDirectories", "additionalDirectories")}}, back
        for text in ("{broken", '{"n": 01}', "[]"):
            put(policy, SETTINGS, text)
            status, out = policy.execute(f"HOME=/root {CLAUDE} --version 2>&1")
            assert status == 2 and "repair it first" in out, (text, status, out)

        # Only a regular file and a folder of the account's own are used, and
        # nothing else is touched.
        def start(directory):
            return policy.execute(f"HOME=/root CLAUDE_CONFIG_DIR={directory} timeout 20 {CLAUDE} --version </dev/null 2>&1", timeout=60)

        policy.succeed("mkdir -p /root/c/{good,linked,device,pipe,nowhere,foreign} /home/sancta/other; echo '{}' > /home/sancta/other/settings.json; chown -R sancta /home/sancta/other")
        # Folders of another account: empty, with a link to a file of root's own,
        # and one that is not there yet; and a folder of root's own that links to
        # a file of root's in such a folder.
        policy.succeed("mkdir /root/c/into /home/sancta/empty /home/sancta/linking; echo '{}' > /home/sancta/linking/kept.json; ln -s /home/sancta/linking/kept.json /root/c/into/settings.json; echo '{}' > /root/c/kept.json; ln -s /root/c/kept.json /home/sancta/linking/settings.json; chown sancta /home/sancta/empty /home/sancta/linking")
        policy.succeed("echo '{}' > /root/c/real.json; ln -s /root/c/real.json /root/c/linked/settings.json; ln -s /dev/null /root/c/device/settings.json; mkfifo /root/c/pipe/settings.json; ln -s /root/c/missing /root/c/nowhere/settings.json; ln -s /home/sancta/other/settings.json /root/c/foreign/settings.json")
        for directory in ("/root/c/good", "/root/c/linked"):
            status, out = start(directory)
            assert status == 0, (directory, out)
            policy.succeed(f"grep -q blockReadsOutsideWorkingDirectories {directory}/settings.json")
        policy.succeed("test -L /root/c/linked/settings.json")
        for directory in ("/root/c/device", "/root/c/pipe", "/root/c/nowhere", "/root/c/foreign", "/root/c/into", "/home/sancta/other", "/home/sancta/empty", "/home/sancta/linking", "/home/sancta/new/deep"):
            status, out = start(directory)
            assert status == 2 and "repair it first" in out, (directory, status, out)
        policy.succeed("test -c /dev/null && test -p /root/c/pipe/settings.json && ! test -e /root/c/missing")
        assert policy.succeed("stat -c %U /home/sancta/other/settings.json; cat /home/sancta/other/settings.json").split() == ["sancta", "{}"]
        assert policy.succeed("cat /root/c/kept.json /home/sancta/linking/kept.json; ls -A /home/sancta/empty").split() == ["{}", "{}"]
        policy.succeed("! test -e /home/sancta/new")
        assert policy.succeed("find /root/c /home/sancta -name '*.tmp'") == ""
  '';
}
