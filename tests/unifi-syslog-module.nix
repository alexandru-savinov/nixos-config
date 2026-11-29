{ lib, self }:
let
  host = self.nixosConfigurations.rpi5-full;
  cfg = host.config;
  firewall = cfg.networking.firewall;
  socket = cfg.systemd.sockets.unifi-syslog;
  receiver = cfg.systemd.services.unifi-syslog.serviceConfig;
  evaluator = cfg.systemd.services.soc-vigil-alarms-unifi;
  schema = import ../modules/services/vigil-schema.nix { inherit lib; };
  contract = name: schema.parse (../hosts/rpi5-full/vigil-contracts + "/unifi-${name}.toml");
  guard = candidate: builtins.any
    (item: !item.assertion && lib.hasPrefix "unifi-syslog requires" item.message)
    candidate.assertions;
  withFirewall = overrides: (host.extendModules {
    modules = [{ networking.firewall = overrides; }];
  }).config;
  feed = contract "feed";
  checks = {
    bind = socket.socketConfig.ListenDatagram == "192.168.1.37:5514"
      && !(socket.socketConfig ? ListenStream)
      && socket.socketConfig.BindToDevice == "end0"
      && socket.socketConfig.IPAddressDeny == "any"
      && socket.socketConfig.IPAddressAllow == "192.168.1.1/32"
      && socket.bindsTo == [ "firewall.service" ]
      && socket.after == [ "firewall.service" ]
      && socket.wantedBy == [ "sockets.target" ];
    firewall = firewall.enable && firewall.backend == "iptables" && !guard cfg
      && lib.hasInfix "iptables -w -I nixos-fw -p udp -d 192.168.1.37/32 --dport 5514 -i end0 -s 192.168.1.1/32 -j nixos-fw-accept" firewall.extraCommands
      && lib.hasInfix "iptables -w -t mangle -I INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -i end0 -j DROP" firewall.extraCommands
      && lib.hasInfix "iptables -w -t mangle -I INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -s 192.168.1.1/32 -j DROP" firewall.extraCommands;
    rejects-public-port = guard (withFirewall { allowedUDPPorts = [ 5514 ]; });
    rejects-interface-range = guard (withFirewall {
      interfaces.tailscale0.allowedUDPPortRanges = [{ from = 5513; to = 5515; }];
    });
    rejects-missing-rules = guard (withFirewall { extraCommands = lib.mkForce ""; });
    rejects-inactive-firewall = guard (withFirewall { enable = false; });
    hardening = cfg.users.users.unifi-syslog.isSystemUser
      && cfg.users.users.unifi-syslog.extraGroups == [ ]
      && receiver.User == "unifi-syslog" && receiver.Group == receiver.User
      && receiver.StateDirectory == "unifi-syslog" && receiver.StateDirectoryMode == "0711"
      && receiver.UMask == "0077" && receiver.ProtectSystem == "strict" && receiver.ProtectHome
      && receiver.NoNewPrivileges && receiver.PrivateNetwork && receiver.PrivateDevices
      && receiver.CapabilityBoundingSet == "" && receiver.RestrictAddressFamilies == [ "AF_UNIX" ]
      && builtins.elem "~socket socketpair connect sendto sendmsg sendmmsg" receiver.SystemCallFilter
      && receiver.StandardInput == "socket" && receiver.StandardOutput == "journal"
      && receiver.MemoryMax == "64M" && receiver.LimitFSIZE == 50331648
      && lib.hasInfix "--sender 192.168.1.1" receiver.ExecStart;
    feed = feed.verifica == "freshness" && feed.prag == "30m" && !feed.page && feed.nivel == "nota"
      && feed.tinta == "/var/lib/unifi-syslog/stats.json";
    alarms = evaluator.wantedBy == [ "vigil.service" ] && evaluator.before == [ "vigil.service" ]
      && evaluator.serviceConfig.User == receiver.User
      && evaluator.serviceConfig.StateDirectory == receiver.StateDirectory
      && lib.hasSuffix "--alarm-stamps" evaluator.serviceConfig.ExecStart
      && lib.all
      (name:
        let alarm = contract name; in
        alarm.verifica == "age" && alarm.prag == "20m" && alarm.picat_dupa == 2
          && alarm.nivel == "incident" && alarm.page
          && alarm.tinta == "/var/lib/unifi-syslog/${name}-clean"
      )
      [ "ips" "admin-burst" "admin-non-lan" "config-change" ];
    full-host-only = !(self.nixosConfigurations.rpi5.config.systemd.sockets ? unifi-syslog);
  };
  failed = builtins.attrNames (lib.filterAttrs (_: passed: !passed) checks);
in
if failed == [ ] then true else throw "FAIL: rpi5 UniFi syslog: ${builtins.toJSON failed}"
