{ config, lib, pkgs, ... }:
let
  name = "unifi-syslog";
  address = "192.168.1.37";
  sender = "192.168.1.1";
  device = "end0";
  port = 5514;
  listen = "${address}:${toString port}";
  match = "-p udp -d ${address}/32 --dport ${toString port}";
  accept = "iptables -w -I nixos-fw ${match} -i ${device} -s ${sender}/32 -j nixos-fw-accept";
  drops = map (restriction: "${match} ! ${restriction} -j DROP") [
    "-i ${device}"
    "-s ${sender}/32"
  ];
  rejectOtherSenders = map
    (rule: "iptables -w -t mangle -C INPUT ${rule} 2>/dev/null || iptables -w -t mangle -I INPUT ${rule}")
    drops;
  firewall = config.networking.firewall;
  deletesPortDrop = line: builtins.match
    ".*-t[[:blank:]]+mangle[[:blank:]]+(-D[[:blank:]]*|--delete[[:blank:]]+)INPUT([[:blank:]]+.*)?[[:blank:]]+--dport[[:blank:]]+${toString port}[[:blank:]].*"
    "${line} " != null;
  opensPort = scope:
    let
      covers = range: range.from <= port && port <= range.to;
    in
    builtins.elem port (scope.allowedUDPPorts ++ scope.allowedTCPPorts)
    || lib.any covers (scope.allowedUDPPortRanges ++ scope.allowedTCPPortRanges);
  python = "${pkgs.python3}/bin/python3 -I ${./unifi-syslog.py}";
  sandbox = {
    User = name;
    Group = name;
    StateDirectory = name;
    StateDirectoryMode = "0700";
    UMask = "0077";
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    PrivateNetwork = true;
    NoNewPrivileges = true;
    CapabilityBoundingSet = "";
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectProc = "invisible";
    RestrictNamespaces = true;
    RestrictSUIDSGID = true;
    RestrictRealtime = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    SystemCallArchitectures = "native";
    RestrictAddressFamilies = [ "AF_UNIX" ];
    SystemCallFilter = [
      "@system-service"
      "~socket socketpair connect sendto sendmsg sendmmsg"
      "~@aio"
    ];
    MemoryMax = "64M";
    TasksMax = 4;
    LimitFSIZE = 50331648; # One 48 MiB segment.
  };
in
{
  assertions = [
    {
      assertion = firewall.enable && firewall.backend == "iptables";
      message = "unifi-syslog requires the enabled iptables firewall.";
    }
    {
      assertion = !opensPort firewall && !lib.any opensPort (builtins.attrValues firewall.interfaces)
        && lib.all (rule: lib.hasInfix rule firewall.extraCommands) ([ accept ] ++ rejectOtherSenders)
        && !lib.any deletesPortDrop (lib.splitString "\n" firewall.extraStopCommands);
      message = "unifi-syslog requires its source/interface firewall rules, forbids deleting its DROP rules on firewall stop, and forbids generic openings of port 5514.";
    }
  ];

  networking.firewall.extraCommands = lib.concatLines (rejectOtherSenders ++ [ accept ]);
  # Keep the DROP rules installed so firewall reloads and stops fail closed.
  # mangle INPUT runs before filter INPUT, including Tailscale's trusted
  # interface and input rules. It leaves forwarded traffic alone.

  users.groups.${name} = { };
  users.users.${name} = {
    isSystemUser = true;
    group = name;
  };

  systemd.sockets.${name} = {
    description = "UniFi gateway syslog input";
    wantedBy = [ "sockets.target" ];
    bindsTo = [ "firewall.service" ];
    after = [ "firewall.service" ];
    socketConfig = {
      # A failed firewall reload can leave the service active without both rules.
      ExecStartPre = map (rule: "${firewall.package}/bin/iptables -w -t mangle -C INPUT ${rule}") drops;
      ListenDatagram = listen;
      # The address bind needs neither end0 nor the LAN address at socket start.
      # The firewall rules enforce ingress on end0.
      FreeBind = true;
      Accept = false;
      IPAddressDeny = "any";
      IPAddressAllow = "${sender}/32";
    };
  };

  systemd.services.${name} = {
    description = "Collect UniFi gateway syslog";
    wantedBy = [ "multi-user.target" ];
    requires = [ "${name}.socket" ];
    partOf = [ "${name}.socket" ];
    after = [ "${name}.socket" ];
    serviceConfig = sandbox // {
      ExecStart = "${python} --sender ${sender}";
      StandardInput = "socket";
      StandardOutput = "journal";
      StandardError = "journal";
      CPUQuota = "20%";
      Nice = 10;
      IOSchedulingClass = "idle";
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };

  systemd.timers.unifi-syslog-drops = {
    description = "Sample the UniFi syslog socket receive-drop counter";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "30s";
      OnUnitActiveSec = "1min";
      AccuracySec = "5s";
    };
  };

  systemd.services.unifi-syslog-drops = {
    description = "Read the UniFi syslog socket receive-drop counter";
    after = [ "${name}.service" ];
    serviceConfig = sandbox // {
      Type = "oneshot";
      # Sample the inherited socket in its host network namespace. The helper
      # cannot open sockets and samples even if no further datagram arrives.
      PrivateNetwork = false;
      ExecStart = "${python} --sample-drops";
      TimeoutStartSec = "15s";
    };
  };
}
