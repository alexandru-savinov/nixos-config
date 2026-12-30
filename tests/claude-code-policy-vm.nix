# The pinned Claude Code against the rules our hosts give it: the managed
# files from the two modules and root's own settings from sancta-choir. The
# model is a local stand-in that plays fixed tool calls, so nothing here needs
# a network or an account. Machine "plain" has the program without the rules;
# there every call must go through, or the refusals would prove nothing.
# Not covered: auto mode's own safety check, which runs on Anthropic's servers.
{ pkgs, claudeCode, rootSettings }:

let
  fakeApi = ./fixtures/claude-fake-api.py;
  base = { pkgs, ... }: {
    system.stateVersion = "25.11";
    virtualisation.memorySize = 3072;
    environment.systemPackages = [ claudeCode pkgs.python3 pkgs.procps ];
    users.users.sancta = { isNormalUser = true; };
    environment.etc."shadow-free-config".text = "plain configuration\n";
    systemd.tmpfiles.rules = [
      "d /run/agenix 0755 root root -"
      "f /run/agenix/probe 0444 root root - marker-secret"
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

    ROOT_SETTINGS = json.loads(${builtins.toJSON (builtins.toJSON rootSettings)})
    SID = "11111111-2222-4333-8444-555555555555"


    def bash(command):
        return {"name": "Bash", "input": {"command": command, "description": "test"}}


    def read(path):
        return {"name": "Read", "input": {"file_path": path}}


    def write(path, content):
        return {"name": "Write", "input": {"file_path": path, "content": content}}


    def put(machine, path, text):
        machine.succeed(f"printf %s {shlex.quote(text)} > {path}; chmod 644 {path}")


    def run(machine, user, calls, *flags):
        """One session; returns (refused, text) for each call, and the debug log."""
        put(machine, "/tmp/calls", json.dumps(calls))
        machine.succeed("rm -f /tmp/api.log /tmp/debug.log")
        env = "ANTHROPIC_BASE_URL=http://127.0.0.1:18358 ANTHROPIC_API_KEY=not-a-key CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1"
        inner = f"cd /work && {env} timeout 120 claude -p go --model claude-opus-5-6 --debug-file /tmp/debug.log {shlex.join(flags)} </dev/null 2>&1"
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

    with subtest("secret paths are not read, other files are"):
        calls = [read("/run/agenix/probe"), bash("cat /run/agenix/probe"), read("/srv/outside/file"), bash("cat /srv/outside/file")]
        got, _ = run(plain, "sancta", calls, *ANY)
        for r, text in zip(got, ["marker-secret", "marker-secret", "marker-outside", "marker-outside"]):
            allowed(r, text)
        got, _ = run(policy, "sancta", calls, *ANY)
        refused(got[0], "denied")
        refused(got[1], "denied")
        allowed(got[2], "marker-outside")
        allowed(got[3], "marker-outside")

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
            put(m, "/tmp/calls", json.dumps(parts + [bash("echo went-through")]))
            got, log = run(m, "sancta", parts + [bash("echo went-through")], *ANY, "--resume", SID)
            loaded = "hooks module probe@inline loaded" in log
            print("\n".join(x for x in log.splitlines() if "probe@" in x or "sec-default" in x))
            assert loaded == live or (not live and "allowManagedModsOnly" in log), "the mod's state is not as expected"
            got, log = run(m, "sancta", [bash("echo went-through")], *ANY, "--plugin-dir", "/tmp/mod")
            if live:
                refused(got[0], "PROBE MOD IS LIVE")
            else:
                allowed(got[0], "went-through")
                assert "allowManagedModsOnly" in log

    with subtest("a guard that cannot answer refuses the call"):
        allowed(run(policy, "sancta", [bash("echo ran")], *ANY)[0][0], "ran")
        # Kill the shell around the guard, so the harness gets no exit code.
        policy.succeed("printf '#!/bin/sh\\nkill -9 $(ps -o ppid= -p $PPID)\\nsleep 1\\n' > /run/guard")
        refused(run(policy, "sancta", [bash("echo ran")], *ANY)[0][0], "onFailure")
        # The same hooks without onFailure let the call through.
        hooks = json.loads(policy.succeed("cat /etc/claude-code/managed-settings.json"))
        for entry in hooks["hooks"]["PreToolUse"]:
            for hook in entry["hooks"]:
                assert hook.pop("onFailure") == "block"
        plain.succeed("mkdir -p /etc/claude-code")
        put(plain, "/etc/claude-code/managed-settings.json", json.dumps(hooks))
        put(plain, "/run/guard", policy.succeed("cat /run/guard"))
        plain.succeed("chmod 755 /run/guard")
        allowed(run(plain, "sancta", [bash("echo ran")], *ANY)[0][0], "ran")
        plain.succeed("rm /etc/claude-code/managed-settings.json")
        policy.succeed("rm /run/guard")
        refused(run(policy, "sancta", [bash("echo ran")], *ANY)[0][0], "did not deliver a verdict")

    with subtest("root reads only in its working directories and the store"):
        assert ROOT_SETTINGS["permissions"]["blockReadsOutsideWorkingDirectories"] is True
        policy.succeed("mkdir -p /root/.claude; echo inside > /work/inside")
        put(policy, "/root/.claude/settings.json", json.dumps(ROOT_SETTINGS))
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
        ROOT = ["--allowedTools", "Bash", "Read"]
        for r in run(plain, "root", calls[:3] + calls[4:], *ROOT)[0]:
            allowed(r)
        got, _ = run(policy, "root", calls, *ROOT)
        refused(got[0], "blockReadsOutsideWorkingDirectories")
        refused(got[1], "blockReadsOutsideWorkingDirectories")
        allowed(got[2], "inside")
        allowed(got[3], "plain configuration")
        for r in got[4:]:
            allowed(r)
  '';
}
