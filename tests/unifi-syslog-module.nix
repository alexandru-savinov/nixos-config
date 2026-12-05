{ lib, self }:
let
  host = self.nixosConfigurations.rpi5-full;
  cfg = host.config;
  firewall = cfg.networking.firewall;
  tiles = cfg.services.gatus-tailscale.endpoints;
  socket = cfg.systemd.sockets.unifi-syslog;
  receiverUnit = cfg.systemd.services.unifi-syslog;
  receiver = receiverUnit.serviceConfig;
  sampler = cfg.systemd.services.unifi-syslog-drops;
  dropTimer = cfg.systemd.timers.unifi-syslog-drops;
  guard = candidate: builtins.any
    (item: !item.assertion && lib.hasPrefix "unifi-syslog requires" item.message)
    candidate.assertions;
  withFirewall = overrides: (host.extendModules {
    modules = [{ networking.firewall = overrides; }];
  }).config;
  deletesSyslogDrop = line: builtins.match
    ".*-t[[:blank:]]+mangle[[:blank:]]+(-D[[:blank:]]*|--delete[[:blank:]]+)INPUT([[:blank:]]+.*)?[[:blank:]]+--dport[[:blank:]]+5514[[:blank:]].*"
    "${line} " != null;
  checks = {
    bind = socket.socketConfig.ListenDatagram == "192.168.1.37:5514"
      && !(socket.socketConfig ? ListenStream)
      && !(socket.socketConfig ? BindToDevice)
      && socket.socketConfig.FreeBind == true
      && socket.socketConfig.IPAddressDeny == "any"
      && socket.socketConfig.IPAddressAllow == "192.168.1.1/32"
      && !lib.any (lib.hasPrefix "sys-subsystem-net-devices-") (socket.bindsTo ++ socket.after)
      && socket.bindsTo == [ "firewall.service" ]
      && socket.after == [ "firewall.service" ]
      && socket.wantedBy == [ "sockets.target" ];
    checks-drops-before-bind = (socket.socketConfig.ExecStartPre or [ ]) == [
      "${firewall.package}/bin/iptables -w -t mangle -C INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -i end0 -j DROP"
      "${firewall.package}/bin/iptables -w -t mangle -C INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -s 192.168.1.1/32 -j DROP"
    ];
    firewall = firewall.enable && firewall.backend == "iptables" && !guard cfg
      && lib.hasInfix "iptables -w -I nixos-fw -p udp -d 192.168.1.37/32 --dport 5514 -i end0 -s 192.168.1.1/32 -j nixos-fw-accept" firewall.extraCommands
      && lib.hasInfix "iptables -w -t mangle -I INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -i end0 -j DROP" firewall.extraCommands
      && lib.hasInfix "iptables -w -t mangle -I INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -s 192.168.1.1/32 -j DROP" firewall.extraCommands
      && !lib.any deletesSyslogDrop (lib.splitString "\n" firewall.extraStopCommands);
    rejects-public-port = guard (withFirewall { allowedUDPPorts = [ 5514 ]; });
    rejects-interface-range = guard (withFirewall {
      interfaces.tailscale0.allowedUDPPortRanges = [{ from = 5513; to = 5515; }];
    });
    rejects-missing-rules = guard (withFirewall { extraCommands = lib.mkForce ""; });
    rejects-drop-removal = guard (withFirewall {
      extraStopCommands = "iptables -w -t mangle -D INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -i end0 -j DROP";
    });
    rejects-drop-removal-with-spacing = guard (withFirewall {
      extraStopCommands = "iptables -w -t  mangle\t-D\t INPUT -p udp -d 192.168.1.37/32  --dport\t5514 ! -s 192.168.1.1/32 -j DROP";
    });
    rejects-long-form-drop-removal = guard (withFirewall {
      extraStopCommands = "iptables -w -t mangle --delete INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -i end0 -j DROP";
    });
    rejects-inactive-firewall = guard (withFirewall { enable = false; });
    hardening = cfg.users.users.unifi-syslog.isSystemUser
      && cfg.users.users.unifi-syslog.extraGroups == [ ]
      && receiver.User == "unifi-syslog" && receiver.Group == receiver.User
      && receiver.StateDirectory == "unifi-syslog" && receiver.StateDirectoryMode == "0700"
      && receiver.UMask == "0077" && receiver.ProtectSystem == "strict" && receiver.ProtectHome
      && receiver.NoNewPrivileges && receiver.PrivateNetwork && receiver.PrivateDevices
      && receiver.CapabilityBoundingSet == "" && receiver.RestrictAddressFamilies == [ "AF_UNIX" ]
      && builtins.elem "~socket socketpair connect sendto sendmsg sendmmsg" receiver.SystemCallFilter
      && builtins.elem "~@aio" receiver.SystemCallFilter
      && receiver.StandardInput == "socket" && receiver.StandardOutput == "journal"
      && receiver.MemoryMax == "64M" && receiver.LimitFSIZE == 50331648
      && receiver.CPUQuota == "20%" && receiver.Nice == 10 && receiver.IOSchedulingClass == "idle"
      && lib.hasInfix "--sender 192.168.1.1" receiver.ExecStart
      && receiverUnit.wantedBy == [ "multi-user.target" ]
      && receiverUnit.requires == [ "unifi-syslog.socket" ]
      && receiverUnit.partOf == [ "unifi-syslog.socket" ]
      && receiverUnit.after == [ "unifi-syslog.socket" ];
    drop-sampling = dropTimer.wantedBy == [ "timers.target" ]
      && dropTimer.timerConfig.OnBootSec == "30s"
      && dropTimer.timerConfig.OnUnitActiveSec == "1min"
      && sampler.after == [ "unifi-syslog.service" ]
      && sampler.serviceConfig.User == receiver.User
      && sampler.serviceConfig.StateDirectory == receiver.StateDirectory
      && sampler.serviceConfig.StateDirectoryMode == receiver.StateDirectoryMode
      && sampler.serviceConfig.UMask == receiver.UMask
      && !sampler.serviceConfig.PrivateNetwork
      && sampler.serviceConfig.CapabilityBoundingSet == ""
      && sampler.serviceConfig.RestrictAddressFamilies == receiver.RestrictAddressFamilies
      && sampler.serviceConfig.SystemCallFilter == receiver.SystemCallFilter
      && lib.hasSuffix "--sample-drops" sampler.serviceConfig.ExecStart;
    no-unifi-monitoring = !(cfg.systemd.services ? soc-vigil-alarms-unifi)
      && !lib.any (lib.hasPrefix "unifi-") (builtins.fromJSON cfg.systemd.services.vigil.environment.VIGIL_PUBLIC_NAMES)
      && !lib.any (lib.hasPrefix "rpi5-vigil-unifi-") (builtins.attrNames tiles);
    full-host-only = !(self.nixosConfigurations.rpi5.config.systemd.sockets ? unifi-syslog);
  };
  failed = builtins.attrNames (lib.filterAttrs (_: passed: !passed) checks);
in
if failed == [ ] then true else throw "FAIL: rpi5 UniFi syslog: ${builtins.toJSON failed}"
