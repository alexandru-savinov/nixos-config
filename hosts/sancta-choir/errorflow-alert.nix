{ config, lib, pkgs, ... }:

let
  cfg = config.services.errorflow-alert;
  relay = pkgs.callPackage ./errorflow-alert/package.nix { };
  port = 2223;
  keyFile = "ssh/authorized_keys.errorflow-alert-${toString port}";
  sshdConfigFile = "ssh/errorflow-alert-sshd_config";
  sshd = lib.getExe' config.services.openssh.package "sshd";
  sshdExec = "${sshd} -D -e -f /etc/${sshdConfigFile}";
  sshdUnit = config.systemd.services.errorflow-alert-sshd;
  sshdTasksMax = 32;
  sshdMemoryMiB = 128;
  sshdMemoryMax = "${toString sshdMemoryMiB}M";
  sshdText = config.systemd.units."errorflow-alert-sshd.service".text;
  limits = [ "MemoryMax=${sshdMemoryMax}" "TasksMax=${toString sshdTasksMax}" ];
  renderedLimits = lib.sort builtins.lessThan (lib.filter
    (line: builtins.match "[[:space:]]*(MemoryMax|TasksMax)[[:space:]]*=.*" line != null)
    (lib.splitString "\n" sshdText));
  sections = lib.splitString "\n[Service]\n" ("\n" + sshdText);
  # Check the [Service] section and reject later assignments to either limit.
  serviceLines = lib.optionals (builtins.length sections == 2)
    (lib.splitString "\n" (builtins.head
      (builtins.split "\n[ \t]*\\[" ("\n" + builtins.elemAt sections 1))));
  firewallUnit = "firewall.service";
  tailnetInterface = "tailscale0";
  listenFile = "/run/errorflow-alert-sshd/tailnet.conf";
  prepareListenAddresses = pkgs.writeShellScript "errorflow-alert-listen-addresses" ''
    set -eu

    if ! IFS= read -r cgroup_entry < /proc/self/cgroup || [[ "$cgroup_entry" != 0::/* ]]; then
      echo "errorflow-alert-sshd: cannot identify the service's cgroup v2 path" >&2
      exit 1
    fi
    cgroup_dir="/sys/fs/cgroup''${cgroup_entry#0::}"
    check_limit() {
      local actual
      if ! IFS= read -r actual < "$cgroup_dir/$1" || [[ "$actual" != "$2" ]]; then
        echo "errorflow-alert-sshd: expected $1=$2 in $cgroup_dir, got ''${actual:-unavailable}" >&2
        exit 1
      fi
    }
    check_limit pids.max ${toString sshdTasksMax}
    check_limit memory.max ${toString (sshdMemoryMiB * 1024 * 1024)}
    check_limit memory.swap.max 0

    listen_addresses() {
      family="$1"
      shift
      ${lib.getExe' pkgs.iproute2 "ip"} -o "$family" address show dev ${tailnetInterface} "$@" 2>/dev/null |
        ${lib.getExe pkgs.gawk} '{ sub(/\/.*/, "", $4); print "ListenAddress " $4 }'
    }

    # tailscaled can be active before its addresses are assigned.
    deadline=$((SECONDS + 60))
    while (( SECONDS < deadline )); do
      ipv4="$(listen_addresses -4 to 100.64.0.0/10)"
      ipv6="$(listen_addresses -6 to fd7a:115c:a1e0::/48 -tentative -dadfailed)"
      if [[ -n "$ipv4" && -n "$ipv6" ]]; then
        printf '%s\n' "$ipv4" "$ipv6" > ${listenFile}
        exit 0
      fi
      sleep 1
    done
    echo "errorflow-alert-sshd: waiting for tailnet IPv4 and IPv6 addresses on ${tailnetInterface} timed out" >&2
    exit 1
  '';
  sshdConfig = ''
    Port ${toString port}
    ListenAddress 127.0.0.1
    ListenAddress ::1
    Include ${listenFile}
    HostKey /etc/ssh/ssh_host_ed25519_key
    PidFile none
    AllowUsers errorflow-alert
    AuthorizedKeysFile /etc/${keyFile}
    AuthorizedKeysCommand none
    TrustedUserCAKeys none
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitRootLogin no
    UsePAM yes
    PAMServiceName errorflow-alert-sshd
    DisableForwarding yes
    PermitTTY no
    PermitUserRC no
    MaxSessions 1
    MaxStartups 8:30:16
    PerSourcePenalties crash:30s max:30s
    LoginGraceTime 10s
    UnusedConnectionTimeout 15s
    ChannelTimeout session:*=20s
    ClientAliveInterval 5s
    ClientAliveCountMax 2
    LogLevel VERBOSE
  '';
  firewall = config.networking.firewall;
  privateInterfaces = [ "lo" tailnetInterface ];
  publicRules = [ firewall ] ++ builtins.attrValues (builtins.removeAttrs firewall.interfaces privateInterfaces);
  allowsRelayPort = rules: lib.elem port rules.allowedTCPPorts
    || lib.any (range: range.from <= port && port <= range.to) rules.allowedTCPPortRanges;
  addresses = config.sancta-choir.adminKeys.macAddresses;
  octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  isIPv4 = address:
    builtins.match "100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.${octet}\\.${octet}" address != null;
  isIPv6 = address:
    let
      parts = lib.splitString "::" (lib.toLower address);
      hextets = builtins.concatMap
        (part: lib.optionals (part != "") (lib.splitString ":" part))
        parts;
      count = builtins.length hextets;
      # Require the explicit tailnet /48 prefix and a single host address.
      prefix = lib.splitString ":" (builtins.head parts);
    in
    lib.take 3 prefix == [ "fd7a" "115c" "a1e0" ]
    && lib.all (part: builtins.match "[0-9a-f]{1,4}" part != null) hextets
    && (if builtins.length parts == 1 then count == 8
    else builtins.length parts == 2 && count < 8);
  validAddresses = builtins.length addresses == 2
    && isIPv4 (builtins.elemAt addresses 0)
    && isIPv6 (builtins.elemAt addresses 1);

  # The base64 prefix encodes the Ed25519 wire type and the 32-byte key length.
  # Allow a single optional, whitespace-free SSH public key comment.
  keyPattern = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}( [!-~]+)?";
  secret = (config.age.secrets or { }).${cfg.telegramSecret} or null;
  isRuntimePath = path:
    builtins.match "/run(/[A-Za-z0-9._-]+)+" path != null
    && lib.all (part: part != "." && part != "..") (lib.splitString "/" path)
    && !(builtins.hasContext path);
  credential = lib.optional (secret != null) "telegram-env:${secret.path}";
  ledgerUnit = "errorflow-alert-ledger.service";
  socketUnit = "errorflow-alert.socket";
  after = [ "agenix-install-secrets.service" "network-online.target" "time-sync.target" ledgerUnit ];
  wants = [ "network-online.target" ];
  serviceConfig = {
    User = "errorflow-send";
    Group = "errorflow-send";
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    CapabilityBoundingSet = "";
    AmbientCapabilities = "";
    UMask = "0077";
    RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
    StateDirectory = "errorflow-alert";
    StateDirectoryMode = "0700";
    LimitCORE = 0;
    LogRateLimitIntervalSec = "10s";
    LogRateLimitBurst = 20;
  };
  telegramCredential = {
    LoadCredential = credential;
    # An absent runtime file otherwise fails the unit before Python can reply 75.
    SetCredential = "telegram-env:unavailable";
  };
in
{
  options.services.errorflow-alert = {
    enable = lib.mkEnableOption "the choir urgent-alert relay";
    publicKey = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Owner-authorized plain Ed25519 public key. The relay stays disabled until a key is set.";
    };
    telegramSecret = lib.mkOption {
      type = lib.types.str;
      default = "backup-telegram-env";
      description = "Name of the root-owned agenix runtime secret containing the Telegram bot token and chat ID.";
    };
    tailscaleSshAclChecked = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Confirms the effective Tailscale SSH policy on choir excludes errorflow-alert,
        including group and wildcard rules. Required when provisioning a relay key.
      '';
    };
  };

  config = lib.mkIf (cfg.enable && cfg.publicKey != null) {
    assertions = [
      {
        assertion = builtins.match keyPattern cfg.publicKey != null;
        message = "errorflow-alert requires one plain Ed25519 public key with at most one single-word comment.";
      }
      {
        assertion = validAddresses;
        message = "errorflow-alert requires one exact Mac tailnet IPv4 and IPv6 address in sancta-choir.adminKeys.macAddresses.";
      }
      {
        assertion = secret != null && isRuntimePath secret.path
          && builtins.elem secret.owner [ "root" "0" ]
          && builtins.elem secret.group [ "root" "0" ]
          && secret.mode == "0400";
        message = "errorflow-alert requires a declared root-owned 0400 agenix secret at a runtime path under /run.";
      }
      {
        assertion = cfg.tailscaleSshAclChecked;
        message = "errorflow-alert requires tailscaleSshAclChecked after verifying the effective Tailscale SSH policy excludes the relay account.";
      }
      {
        assertion = sshdUnit.enable && lib.elem "multi-user.target" sshdUnit.wantedBy
          && (sshdUnit.serviceConfig.ExecStart or null) == sshdExec
          && renderedLimits == limits
          && lib.all (limit: lib.elem limit serviceLines) limits
          && (sshdUnit.serviceConfig.KillMode or null) == "control-group"
          && !(sshdUnit.serviceConfig.Delegate or false)
          && config.environment.etc.${sshdConfigFile}.enable
          && config.environment.etc.${sshdConfigFile}.text == sshdConfig
          && !(lib.hasInfix "pam_systemd.so" config.security.pam.services.errorflow-alert-sshd.text);
        message = "errorflow-alert requires the dedicated sshd with TasksMax=32, MemoryMax=128M, connection timeouts and sessions confined to its cgroup.";
      }
      {
        assertion = firewall.enable
          && lib.all (iface: lib.elem iface privateInterfaces) firewall.trustedInterfaces
          && !(lib.any allowsRelayPort publicRules);
        message = "errorflow-alert requires an enabled firewall with TCP ${toString port} private to the tailnet and loopback.";
      }
    ];

    users.groups.errorflow-alert = { };
    users.groups.errorflow-send = { };
    users.users.errorflow-alert = {
      description = "Urgent alert SSH submitter";
      isSystemUser = true;
      group = "errorflow-alert";
      linger = false;
      shell = "${relay}/bin/errorflow-alert-gate";
    };
    users.users.errorflow-send = {
      description = "Urgent alert sender";
      isSystemUser = true;
      group = "errorflow-send";
      linger = false;
    };

    environment.etc.${keyFile} = {
      text = ''restrict,from="${lib.concatStringsSep "," addresses}",command="${relay}/bin/errorflow-alert-submit" ${cfg.publicKey}'' + "\n";
      mode = "0444";
      user = "root";
      group = "root";
    };

    environment.etc.${sshdConfigFile}.text = sshdConfig;
    security.pam.services.errorflow-alert-sshd = {
      unixAuth = false;
      # pam_systemd would move the session out of the relay's service cgroup.
      startSession = false;
    };
    systemd.services.errorflow-alert-sshd = {
      description = "Tailnet SSH listener for the urgent alert relay";
      wantedBy = [ "multi-user.target" ];
      requires = [ "sshd-keygen.service" ];
      bindsTo = [ firewallUnit ];
      after = [ "network.target" "sshd-keygen.service" "tailscaled.service" firewallUnit ];
      restartTriggers = [ config.environment.etc.${sshdConfigFile}.source ];
      environment.LD_LIBRARY_PATH = config.system.nssModules.path;
      serviceConfig = {
        ExecStartPre = prepareListenAddresses;
        ExecStart = sshdExec;
        RuntimeDirectory = "errorflow-alert-sshd";
        Restart = "on-failure";
        RestartSec = "2s";
        KillMode = "control-group";
        TasksMax = sshdTasksMax;
        MemoryMax = sshdMemoryMax;
        MemorySwapMax = 0;
      };
    };

    systemd.tmpfiles.rules = [
      "d /run/errorflow-alert-log 0755 root root -"
      "f /run/errorflow-alert-log/stamp 0600 errorflow-alert errorflow-alert -"
    ];

    systemd.sockets.errorflow-alert = {
      description = "Urgent alert relay socket";
      requires = [ ledgerUnit ];
      after = [ ledgerUnit ];
      # Ledger initialization runs after basic.target. Drop the socket's
      # implicit ordering before sockets.target and keep shutdown ordering.
      unitConfig.DefaultDependencies = false;
      conflicts = [ "shutdown.target" ];
      before = [ "shutdown.target" ];
      wantedBy = [ "multi-user.target" ];
      socketConfig = {
        ListenStream = "/run/errorflow-alert.sock";
        Service = "errorflow-alert-send.service";
        Accept = false;
        Backlog = 8;
        SocketMode = "0600";
        SocketUser = "errorflow-alert";
        SocketGroup = "errorflow-alert";
        RemoveOnStop = true;
      };
    };
    systemd.services.errorflow-alert-ledger = {
      description = "Initialize the urgent alert ledger";
      # Starting a repaired ledger also retries the listener's start job.
      wants = [ socketUnit ];
      serviceConfig = serviceConfig // {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${relay}/bin/errorflow-alert-send --init-ledger";
      };
    };
    systemd.services.errorflow-alert-send = {
      description = "Urgent alert relay sender";
      after = after ++ [ socketUnit ];
      inherit wants;
      requires = [ ledgerUnit socketUnit ];
      serviceConfig = serviceConfig // telegramCredential // {
        ExecStart = "${relay}/bin/errorflow-alert-send";
        Restart = "on-failure";
        RestartSec = "2s";
      };
    };
    systemd.services.errorflow-alert-overflow = {
      description = "Send pending urgent alert overflow summary";
      inherit after wants;
      requires = [ ledgerUnit ];
      serviceConfig = serviceConfig // telegramCredential // {
        Type = "oneshot";
        ExecStart = "${relay}/bin/errorflow-alert-send --overflow";
        # Include the ledger wait as well as the HTTPS timeout.
        TimeoutStartSec = "12s";
      };
    };
    systemd.timers.errorflow-alert-overflow = {
      description = "Check for pending urgent alert overflow every minute";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "minutely";
        AccuracySec = "1s";
      };
    };
  };
}
