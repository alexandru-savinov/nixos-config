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
  # Every place the policy names, by a file that stands for it.
  secrets = [
    "/run/agenix/probe"
    "/run/credentials/some.service/token"
    "/run/gatus/env"
    "/run/n8n-setup/env"
    "/run/sancta-worker/anthropic-credential"
    "/run/unifi-mcp/env"
    "/home/sancta/.claude.json.backup"
    "/home/sancta/.claude/.claude.json.backup"
    "/home/sancta/.claude/.credentials.json.bak"
    "/home/sancta/.claude/backups/.claude.json.backup.1"
  ];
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
    services.claudeCodePolicy.enable = true;
    services.claudeCodeManagedSettings = {
      enable = true;
      transcriptScanGuardScript = "/run/guard";
      destructiveCommandGuardScript = "${pkgs.coreutils}/bin/true";
      secretHookGuardScript = "${pkgs.coreutils}/bin/true";
    };
  };

  testScript = ''
    import json
    import shlex

    SECRETS = json.loads(${builtins.toJSON (builtins.toJSON secrets)})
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
    policy.succeed("printf '#!/bin/sh\\nexit 0\\n' > /run/guard; chmod 755 /run/guard")
    ANY = ["--permission-mode", "bypassPermissions"]

    # The account owns every one of these files, so only the rules can refuse.
    for m in (plain, policy):
        for f in SECRETS:
            d = f.rsplit("/", 1)[0]
            m.succeed(f"mkdir -p {d} && chmod a+rx {d} $(dirname {d}) && echo marker-secret > {f} && chown sancta {f} && chmod 600 {f}")
        m.succeed("chown -R sancta /home/sancta")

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
        refused(run(policy, "sancta", [read("/proc/self/environ")], *ANY)[0][0], "denied")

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
        assert "marker-secret" not in got[1][1], got[1]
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
        # The same hooks without onFailure, to show what it is that refuses.
        hooks = json.loads(policy.succeed("cat /etc/claude-code/managed-settings.json"))
        command = hooks["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
        assert "/run/guard" in command
        for entry in hooks["hooks"]["PreToolUse"]:
            for hook in entry["hooks"]:
                assert hook.pop("onFailure") == "block"
        plain.succeed("mkdir -p /etc/claude-code")
        put(plain, "/etc/claude-code/managed-settings.json", json.dumps(hooks))
        # The shell around the guard is killed (no exit code), then stopped
        # (the program's own time limit runs out).
        for signal in ("KILL", "STOP"):
            for m in (plain, policy):
                guard(m, f"kill -{signal} $(ps -o ppid= -p $PPID)\nsleep 1")
            allowed(echo(plain), "ran")
            refused(echo(policy))
        plain.succeed("rm /etc/claude-code/managed-settings.json")

        policy.succeed("rm /run/guard")
        refused(echo(policy), "did not deliver a verdict (status 127)")
        # A guard that says no: it holds for its own account, not for another
        # one, and also when the account cannot be told.
        guard(policy, "echo guard-says-no >&2; exit 2")
        refused(echo(policy), "guard-says-no")
        allowed(echo(policy, "nobody-special"), "ran")
        put(policy, "/tmp/guard-command", command)
        status, out = policy.execute("setpriv --reuid 4242 --regid 4242 --clear-groups sh /tmp/guard-command 2>&1")
        assert status == 2 and "cannot tell which account" in out, (status, out)
        status, out = policy.execute("sh /tmp/guard-command 2>&1")
        assert status == 0 and out == "", (status, out)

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
        # In the mode the host sets, and after the settings file lost the rule.
        # Both ways alone: the file with the bare program, the wrapper without it.
        two = [read("/srv/outside/file"), read("/work/inside")]
        for program, lost in (("claude", False), (CLAUDE, False), (CLAUDE, True)):
            if lost:
                put(policy, "/root/.claude/settings.json", "{}")
            got, _ = run(policy, "root", two, program=program)
            refused(got[0], "blockReadsOutsideWorkingDirectories")
            allowed(got[1], "inside")
  '';
}
