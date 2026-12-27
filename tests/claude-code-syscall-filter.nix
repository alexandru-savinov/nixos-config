# claude-code under a systemd syscall filter (draft experiment, not wired into the flake).
#
# Question: does a claude-code process started by a oneshot unit with
#   SystemCallFilter = [ "@system-service" "~@privileged" ]
# get killed (SIGSYS, signal 31), and which syscall does the kernel's
# seccomp audit record name? And does SystemCallErrorNumber = "EPERM" stop
# the kill without widening the filter?
#
# Two claude-code versions: 2.1.25 (nixos-25.11 3e20095) and 2.1.358
# (nixos-unstable cdaea04). The VM has no network and the token is a
# synthetic invalid value, so a run can end at the first network call
# before it reaches the call that is killed; the test then reports that
# case instead of claiming a result.
#
# Run: nix build -L --file tests/claude-code-syscall-filter.nix
let
  pin = rev: hash: builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/${rev}.tar.gz";
    sha256 = hash;
  };
  unfree = { allowUnfreePredicate = p: (p.pname or "") == "claude-code"; };
  pkgs = import
    (pin "3e20095fe3c6cbb1ddcef89b26969a69a1570776"
      "sha256-SEzUWw2Rf5Ki3bcM26nSKgbeoqi2uYy8IHVBqOKjX3w=")
    {
      system = "x86_64-linux";
      config = unfree;
    };
  newer = import
    (pin "cdaea047fcab9e534ffff5011e32872ec500665d"
      "sha256-2rvXFYkA23euPm2t5DRYd3QPDFRqZ29gRciOCJCUpuU=")
    {
      system = "x86_64-linux";
      config = unfree;
    };
  clients = {
    old = pkgs.claude-code;
    new = newer.claude-code;
  };
  hardening = {
    Type = "oneshot";
    DynamicUser = true;
    StateDirectory = "%N";
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    ProtectProc = "invisible";
    RestrictSUIDSGID = true;
    RestrictRealtime = true;
    LockPersonality = true;
    CapabilityBoundingSet = "";
    AmbientCapabilities = "";
    SystemCallArchitectures = "native";
    RemoveIPC = true;
    KeyringMode = "private";
    LimitCORE = 0;
    RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
    RestrictNamespaces = true;
    SystemCallFilter = [ "@system-service" "~@privileged" ];
    MemoryMax = "1G";
    TimeoutStartSec = "5min";
  };
  run = client: pkgs.writeShellScript "claude-filtered-run" ''
    export HOME=$STATE_DIRECTORY
    export DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
    export CLAUDE_CODE_OAUTH_TOKEN=synthetic-invalid-test-value
    echo "test input" | ${client}/bin/claude -p --tools "" --strict-mcp-config \
      --mcp-config '{"mcpServers":{}}' --disable-slash-commands --no-session-persistence \
      --output-format text --system-prompt "Reply OK."
  '';
  # A harmless MCP server for the positive control: it answers the handshake and offers no tools.
  fakeMcp = pkgs.writers.writePython3 "fake-mcp" { } ''
    import json
    import sys

    for line in sys.stdin:
        msg = json.loads(line)
        if "id" not in msg:
            continue
        reply = {"jsonrpc": "2.0", "id": msg["id"], "result": {}}
        if msg.get("method") == "initialize":
            reply["result"] = {
                "protocolVersion": msg["params"]["protocolVersion"],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake", "version": "0"},
            }
        elif msg.get("method") == "tools/list":
            reply["result"] = {"tools": []}
        print(json.dumps(reply), flush=True)
  '';
  userConfig = pkgs.writeText "claude.json" (builtins.toJSON {
    mcpServers.fake = { type = "stdio"; command = "${fakeMcp}"; args = [ ]; };
  });
  # Init event check: which tools and MCP servers does the client report with these flags?
  #   notools  --tools "" and an empty strict MCP config
  #   control  the same without --tools ""
  #   strict   as notools, with the fake MCP server in the user config: must report 0 servers
  #   loose    as strict, without the two MCP flags: must report 1 server
  initRun = pkgs.writeShellScript "claude-init-event" ''
    home=$(mktemp -d)
    export HOME=$home DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
    export CLAUDE_CODE_OAUTH_TOKEN=synthetic-invalid-test-value
    unset CLAUDE_CONFIG_DIR
    cd "$home"
    mode=$1
    set --
    case $mode in strict | loose) cp ${userConfig} "$home/.claude.json"; chmod 600 "$home/.claude.json" ;; esac
    [ "$mode" = control ] || set -- "$@" --tools ""
    [ "$mode" = loose ] || set -- "$@" --strict-mcp-config --mcp-config '{"mcpServers":{}}'
    echo "test input" | timeout -k 10 120 ${clients.new}/bin/claude -p --model claude-haiku-5-5 "$@" \
      --disable-slash-commands \
      --no-session-persistence --output-format stream-json --verbose --system-prompt "Reply OK." || true
  '';
  units = builtins.listToAttrs (builtins.concatMap
    (name: [
      {
        name = "claude-${name}-kill";
        value = { serviceConfig = hardening // { ExecStart = run clients.${name}; }; };
      }
      {
        name = "claude-${name}-eperm";
        value = {
          serviceConfig = hardening // {
            ExecStart = run clients.${name};
            SystemCallErrorNumber = "EPERM";
          };
        };
      }
    ]) [ "old" "new" ]);
in
pkgs.testers.runNixOSTest {
  name = "claude-code-syscall-filter";
  nodes.machine = {
    virtualisation.memorySize = 3072;
    # Kernel audit on, no auditd: seccomp records (type 1326) go to the kernel log.
    security.audit.enable = true;
    boot.kernel.sysctl."kernel.seccomp.actions_logged" = "kill_process kill_thread errno log";
    systemd.services = units;
  };
  testScript = ''
    import re
    machine.wait_for_unit("multi-user.target")
    results = {}
    for client in ("old", "new"):
        for mode in ("kill", "eperm"):
            unit = f"claude-{client}-{mode}.service"
            machine.execute(f"systemctl start {unit}")
            code = machine.succeed(f"systemctl show {unit} -p ExecMainCode --value").strip()
            status = machine.succeed(f"systemctl show {unit} -p ExecMainStatus --value").strip()
            results[(client, mode)] = (code, status)
            print(f"RESULT {client} {mode}: ExecMainCode={code} ExecMainStatus={status}")
    # Kernel seccomp audit records (type 1326) name the syscall number of each kill or errno.
    klog = machine.succeed("journalctl -k -b --no-pager -o cat")
    seen = sorted({(m.group(1), m.group(2)) for m in
                   re.finditer(r"type=1326.*?syscall=(\d+).*?code=(0x[0-9a-f]+)", klog)})
    for syscall, action in seen:
        print(f"SECCOMP syscall={syscall} action={action}")
    # CLD_KILLED is ExecMainCode 2; SIGSYS is 31. The unit's main process is a shell, so a killed
    # client shows as the shell exiting 128+31 = 159.
    def sigsys(result):
        return result in (("2", "31"), ("1", "159"))
    for client in ("old", "new"):
        killed = sigsys(results[(client, "kill")])
        print(f"VERDICT {client}: " + ("red reproduced (SIGSYS)" if killed else "red NOT reproduced"))
        eperm_killed = sigsys(results[(client, "eperm")])
        print(f"VERDICT {client} with EPERM: " + ("still killed" if eperm_killed else "not killed"))
        assert not eperm_killed, f"{client}: EPERM did not stop the kill"
    import json
    counts = {}
    for mode in ("notools", "control", "strict", "loose"):
        out = machine.succeed(f"${initRun} {mode}")
        inits = []
        for line in out.splitlines():
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if event.get("type") == "system" and event.get("subtype") == "init":
                inits.append(event)
        if not inits:
            print(f"INIT {mode}: no init event")
            continue
        event = inits[0]
        tools = event.get("tools")
        servers = event.get("mcp_servers")
        print(f"INIT {mode}: tools={len(tools) if isinstance(tools, list) else 'absent'} "
              f"mcp_servers={len(servers) if isinstance(servers, list) else 'absent'} "
              f"keys={','.join(sorted(event))}")
        counts[mode] = len(servers) if isinstance(servers, list) else None
    ok = counts.get("strict") == 0 and counts.get("loose") == 1
    print("VERDICT mcp control: " + ("strict hides the planted server, loose shows it" if ok else f"FAIL {counts}"))
    assert ok, f"mcp control: {counts}"
  '';
}
