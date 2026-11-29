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
  removeDrops = map (rule: "iptables -w -t mangle -D INPUT ${rule} 2>/dev/null || true") drops;
  firewall = config.networking.firewall;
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
    # Vigil can stat the fixed paths. The receiver's event and stats files
    # and metadata remain private to the receiver and root.
    StateDirectoryMode = "0711";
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
        && lib.all (rule: lib.hasInfix rule firewall.extraStopCommands) removeDrops;
      message = "unifi-syslog requires its source/interface firewall rules and forbids generic openings of port 5514.";
    }
  ];

  networking.firewall.extraCommands = lib.concatLines (rejectOtherSenders ++ [ accept ]);
  networking.firewall.extraStopCommands = lib.concatLines removeDrops;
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
      ListenDatagram = listen;
      BindToDevice = device;
      FreeBind = true; # end0 can exist before DHCP assigns the LAN address.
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
      ExecStart = "${python} --sender ${sender} --lan 192.168.1.0/24 --lan 192.168.30.0/24";
      StandardInput = "socket";
      StandardOutput = "journal";
      StandardError = "journal";
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };

  # Refresh one shared snapshot before Vigil samples the UniFi contracts.
  systemd.services.soc-vigil-alarms-unifi = {
    description = "Evaluate UniFi events for the SOC Vigil alarms";
    wantedBy = [ "vigil.service" ];
    before = [ "vigil.service" ];
    after = [ "${name}.service" ];
    serviceConfig = sandbox // {
      Type = "oneshot";
      # Read the host socket's /proc/net/udp row without opening network sockets.
      PrivateNetwork = false;
      ExecStartPre = "${pkgs.coreutils}/bin/rm -f /var/lib/${name}/evidence.json";
      ExecStart = "${python} --evaluate";
      TimeoutStartSec = "15s";
    };
  };
}
