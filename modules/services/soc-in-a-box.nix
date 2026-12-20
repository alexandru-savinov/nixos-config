# Host security monitoring in one file: the Linux audit trail (auditd) plus
# CrowdSec reading sshd from the journal. Detection only: there is no
# firewall bouncer here, so CrowdSec decisions are not applied to the host
# firewall. Banning is a later, council-gated step (Vigil horizon, phase 4).
#
# Import it in a host's configuration.nix; there is no separate enable switch.
# Everything stays on the host: auditd writes to /var/log/audit, CrowdSec's
# local API listens on loopback only, and the Central API / console are off.
{ config, lib, ... }:

let
  # Local API on loopback. Not 8080: that port is the conventional loopback
  # target for Tailscale Serve in this repo, and LAPI must never sit behind it.
  lapiListen = "127.0.0.1:8095";

  # Address ranges neither CrowdSec nor fail2ban may ever act on: the tailnet
  # (CGNAT + Tailscale ULA), loopback, and private LAN ranges. One list for
  # both engines, so an exemption cannot exist in one and be missing in the
  # other. The tailnet is choir's admin path; a ban there is a lockout that
  # only the Hetzner web console can undo.
  neverBan = [
    "100.64.0.0/10"
    "fd7a:115c:a1e0::/48"
    "127.0.0.0/8"
    "::1/128"
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
  ];
in
{
  # ── auditd: kernel audit trail with a hard size cap ─────────────────────
  security.auditd = {
    enable = true;
    settings = {
      # 4 files x 8 MiB, rotated: the audit log never exceeds ~32 MiB.
      max_log_file = 8;
      num_logs = 4;
      max_log_file_action = "rotate";
      # Low-disk behaviour (MiB of free space on /var/log/audit's filesystem):
      # warn to syslog first, then stop writing audit records. Never halt or
      # drop to single-user mode: on a headless VPS that is an outage that
      # needs the console (halt/single are deliberately not used).
      # space_left is 4096 MiB so the syslog warning fires well before the
      # 512 MiB suspend threshold below.
      space_left = 4096;
      space_left_action = "syslog";
      admin_space_left = 512;
      admin_space_left_action = "suspend";
      disk_full_action = "suspend";
      disk_error_action = "syslog";
    };
  };

  security.audit = {
    enable = true;
    # On audit subsystem errors, log to the kernel ring buffer; never panic.
    failureMode = "printk";
    # Records the kernel queues for auditd before it starts dropping. One
    # execve is several records, and bursts (builds, deploys) arrive at once;
    # 32768 is a few tens of MB at worst. A full backlog makes the syscalling
    # process wait (backlog_wait_time) instead of dropping straight away.
    backlogLimit = 32768;
    # No per-second record limit: a rate limit drops records silently (they
    # only show up in the `lost` counter). The size of the trail on disk is
    # bounded by auditd's rotation above, not here.
    rateLimit = 0;
    rules = [
      # 1. agenix-decrypted secrets: any read, write or attribute change.
      #    /run/agenix is a symlink into this directory; watch the real tree.
      #    `auditctl -R` stops at the first rule the kernel rejects, and the
      #    unit's ExecStopPost then deletes every rule, so no watch here may
      #    be able to fail. A missing leaf does not fail: the kernel resolves
      #    a watch through its parent directory (kernel/audit_watch.c,
      #    audit_get_nd) and only a missing PARENT is an error. Every watched
      #    path below has a parent that always exists (/run, /etc, /etc/ssh).
      "-w ${config.age.secretsMountPoint} -p rwa -k agenix-secrets"

      # 2. sudo policy changes. The NixOS-generated /etc/sudoers has no
      #    @includedir, so it is the whole policy; adding a drop-in directory
      #    would first need a change to this watched file. (No sudoers.d watch:
      #    the path does not exist on NixOS, and a watch that fails to load
      #    can stop `auditctl -R` before the rules after it.)
      "-w /etc/sudoers -p wa -k sudoers"

      # 3. sshd configuration changes.
      "-w /etc/ssh/sshd_config -p wa -k sshd-config"

      # 4. account database changes, one key for the group.
      "-w /etc/passwd -p wa -k identity"
      "-w /etc/shadow -p wa -k identity"
      "-w /etc/group -p wa -k identity"

      # 5. commands run as root from any login session (sudo and friends),
      #    on both syscall ABIs. "Login session" means auid is set, the same
      #    definition the other rules and the classifier use; no uid floor.
      "-a always,exit -F arch=b64 -S execve -F euid=0 -F auid!=unset -k root-exec"
      "-a always,exit -F arch=b32 -S execve -F euid=0 -F auid!=unset -k root-exec"
    ];
  };

  # ── CrowdSec: sshd detection from the journal, local decisions only ─────
  #
  # One banning engine for sshd: fail2ban's sshd jail (hosts/common.nix) is
  # the only thing that blocks an address. CrowdSec reads the same journal
  # detect-only (no bouncer, see the header), so the two never stack bans on
  # the admin path. An IP fail2ban has banned shows in
  # `fail2ban-client status sshd`; an IP CrowdSec has only flagged (not
  # blocked) shows in `cscli decisions list`.
  services.fail2ban.ignoreIP = neverBan;

  services.crowdsec = {
    enable = true;

    hub = {
      collections = [ "crowdsecurity/sshd" ];
      # journalctl output is syslog-formatted; these parse it before the
      # sshd parser runs.
      parsers = [
        "crowdsecurity/syslog-logs"
        "crowdsecurity/dateparse-enrich"
      ];
    };

    settings = {
      acquisitions = [
        {
          source = "journalctl";
          journalctl_filter = [ "_SYSTEMD_UNIT=sshd.service" ];
          labels.type = "syslog";
        }
      ];

      parsers.s02Enrich = [
        {
          name = "local/never-ban-own-networks";
          description = "Never act on the tailnet, loopback or private LAN ranges";
          whitelist = {
            reason = "own networks";
            cidr = neverBan;
          };
        }
      ];
      config = {
        # Keep the existing database, hub and local API credentials in place.
        config_paths.data_dir = "/var/lib/crowdsec/state";
        db_config.use_wal = true;

        api.server = {
          enable = true;
          listen_uri = lapiListen;
          # Without Central API credentials, CrowdSec runs locally.
          online_client.credentials_path = null;
        };
        # Metrics stay on loopback (read by `cscli metrics`).
        prometheus = {
          listen_addr = "127.0.0.1";
          listen_port = 6060;
        };
      };

      console.configuration = {
        share_manual_decisions = false;
        share_custom = false;
        share_tainted = false;
        share_context = false;
      };
    };
  };

  # NixOS 26.11's CrowdSec units dropped restrictions the 25.11 unit had
  # (PrivateUsers=true; ProtectKernelLogs=true on the daemon); this host reads
  # the SSH journal only, so both units get them back. Hub setup moved to
  # crowdsec-setup, which the daemon only Wants; Requires makes a failed setup
  # stop the daemon, so the failure shows on the monitored unit.
  systemd.services.crowdsec = {
    requires = [ "crowdsec-setup.service" ];
    serviceConfig = {
      PrivateUsers = lib.mkForce true;
      ProtectKernelLogs = lib.mkForce true;
    };
  };
  # The module's setup unit runs `+chown -R crowdsec:crowdsec <plugin_dir>`
  # as root outside the sandbox, on a directory the crowdsec account can
  # write. This host configures no notification plugins, so the plugin
  # copies stay root-owned and the privileged step is removed.
  systemd.services.crowdsec-setup.serviceConfig = {
    ExecStartPre = lib.mkForce [ ];
    PrivateUsers = lib.mkForce true;
    ProtectKernelLogs = lib.mkForce true;
  };

  assertions = [
    {
      assertion = lib.hasPrefix "127.0.0.1:" config.services.crowdsec.settings.config.api.server.listen_uri;
      message = "soc-in-a-box: the CrowdSec local API must listen on 127.0.0.1 only.";
    }
    {
      assertion = config.services.crowdsec.settings.config.api.server.online_client.credentials_path == null
        && config.services.crowdsec.settings.console.enrollKeyFile == null;
      message = "soc-in-a-box: CrowdSec Central API and console must stay disabled.";
    }
    {
      assertion = lib.all (cidr: lib.elem cidr config.services.fail2ban.ignoreIP) [
        "100.64.0.0/10"
        "fd7a:115c:a1e0::/48"
      ];
      message = "soc-in-a-box: fail2ban must never ban the tailnet (the admin path).";
    }
  ];
}
