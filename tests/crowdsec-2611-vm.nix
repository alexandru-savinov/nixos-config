{ pkgs, legacyCrowdsec }:

let
  inherit (pkgs) lib;
  hubRev = "7f790e23f85e8d919d755d0ad6ef60a447d58006";
  hubArchive = pkgs.fetchurl {
    url = "https://codeload.github.com/crowdsecurity/hub/tar.gz/${hubRev}";
    hash = "sha256-pmEyAjuPsFGzfD6qWl2vyw3SfWlx7HwUD5D2zOPAM0U=";
  };
  hub = pkgs.runCommand "crowdsec-test-hub" { } ''
    mkdir -p "$out/${hubRev}"
    tar -xzf ${hubArchive} --strip-components=1 -C "$out/${hubRev}"
  '';
  hubAddress = "127.0.0.1:18080";
  legacyState = "/tmp/crowdsec-25.11-state";
  # Names from origin/main's NixOS 25.11 module and choir configuration.
  stateDir = "/var/lib/crowdsec/state";
  database = "${stateDir}/crowdsec.db";
  credentials = "${stateDir}/local_api_credentials.yaml";
  legacyConfig = pkgs.writeText "crowdsec-25.11-seed.yaml" (builtins.toJSON {
    common.log_media = "stdout";
    config_paths = {
      config_dir = legacyState;
      data_dir = legacyState;
      hub_dir = "${legacyState}/hub";
      index_path = "${legacyState}/hub/.index.json";
    };
    db_config = {
      type = "sqlite";
      db_path = "${legacyState}/crowdsec.db";
      use_wal = true;
    };
    api = {
      client.credentials_path = "${legacyState}/local_api_credentials.yaml";
      server = {
        enable = true;
        listen_uri = "127.0.0.1:8095";
        online_client = null;
        # The 25.11 cscli loads the LAPI to add a machine and needs a
        # profiles file; use the one that package ships.
        profiles_path = "${legacyCrowdsec}/share/crowdsec/config/profiles.yaml";
      };
    };
  });
in
pkgs.testers.runNixOSTest {
  name = "crowdsec-2611";
  nodes.choir = { config, ... }: {
    imports = [
      ../hosts/common.nix
      ../modules/services/soc-in-a-box.nix
      ../modules/services/soc-vigil-alarms.nix
    ];

    options.age.secretsMountPoint = lib.mkOption {
      type = lib.types.str;
      default = "/run/agenix";
    };

    config = {
      system.stateVersion = "25.05";
      services.openssh.openFirewall = false;
      services.soc-vigil-alarms.enable = true;
      systemd.tmpfiles.rules = [ "d ${config.age.secretsMountPoint} 0755 root root -" ];
      systemd.services.audit-rules-nixos.after = [ "systemd-tmpfiles-setup.service" ];

      # Start the real setup and daemon manually once the copied state exists.
      systemd.services.crowdsec-setup.wantedBy = lib.mkForce [ ];
      systemd.services.crowdsec.wantedBy = lib.mkForce [ ];
      systemd.timers.soc-alarm-bans.wantedBy = lib.mkForce [ ];

      # Serve the real Hub collection offline and leave the NixOS setup in place.
      services.crowdsec.settings.config = {
        common.log_level = "debug";
        cscli = {
          hub_branch = hubRev;
          __hub_url_template__ = "http://${hubAddress}/%s/%s";
        };
      };
      systemd.services.crowdsec-hub-fixture = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 18080 --bind 127.0.0.1 --directory ${hub}";
      };
      # Exercise the null override even if credentials exist at the packaged
      # config's default path. Any request using these reaches the test server.
      environment.etc."crowdsec/online_api_credentials.yaml".text = ''
        url: http://${hubAddress}/unexpected-capi/
        login: capi-fixture
        password: capi-fixture
      '';
    };
  };

  testScript = { nodes, ... }:
    let
      cfg = nodes.choir.services.crowdsec;
      cscli = lib.getExe' cfg.package "cscli";
      effective = cfg.settings.config;
    in
    assert effective.config_paths.data_dir == stateDir;
    assert effective.db_config.db_path == database;
    assert effective.api.client.credentials_path == credentials;
    assert cfg.settings.console.enrollKeyFile == null;
    ''
      import json
      import shlex

      start_all()
      choir.wait_for_unit("sshd.service")
      choir.wait_for_unit("fail2ban.service")
      choir.wait_until_succeeds("fail2ban-client status sshd", timeout=30)
      choir.wait_for_unit("systemd-tmpfiles-setup.service")
      choir.wait_until_succeeds("curl -fsS http://${hubAddress}/${hubRev}/.index.json >/dev/null", timeout=30)
      choir.fail("systemctl is-active --quiet crowdsec.service")

      def database_id():
          return choir.succeed("stat -c '%d:%i' ${database}").strip()

      with subtest("the new service uses the copied 25.11 database and machine credentials"):
          choir.succeed("""
              set -eu
              install -d -m 0700 -o ${cfg.user} -g ${cfg.group} ${legacyState}
              runuser -u ${cfg.user} -- ${lib.getExe' legacyCrowdsec "cscli"} -c ${legacyConfig} machines add legacy-choir --auto
              cp -a ${legacyState}/. ${stateDir}/
              test -s ${database}
              test -s ${credentials}
          """)
          copied_database = database_id()
          choir.succeed("systemctl start crowdsec-setup.service crowdsec.service", timeout=120)
          choir.wait_for_unit("crowdsec.service")
          assert database_id() == copied_database
          choir.succeed("cmp ${legacyState}/local_api_credentials.yaml ${credentials}")
          choir.succeed("${cscli} lapi status")

      with subtest("hub setup ran sandboxed, with no privileged step, and left the plugins root-owned"):
          setup = choir.succeed(
              "systemctl show crowdsec-setup.service -p Result -p ExecMainStatus -p PrivateUsers -p ExecStartPre"
          )
          print(setup)
          assert "Result=success" in setup, setup
          assert "ExecMainStatus=0" in setup, setup
          assert "PrivateUsers=yes" in setup, setup
          assert "chown" not in setup, setup
          owners = choir.succeed(
              "find ${cfg.settings.config.config_paths.plugin_dir} -mindepth 1 -printf '%u:%g %p\\n'"
          )
          print(owners)
          assert owners.strip(), "no plugin files"
          assert all(line.startswith("root:root ") for line in owners.strip().splitlines()), owners

          choir.succeed("systemctl restart crowdsec.service", timeout=120)
          choir.wait_for_unit("crowdsec.service")
          assert database_id() == copied_database
          choir.succeed("cmp ${legacyState}/local_api_credentials.yaml ${credentials}")
          choir.succeed("${cscli} lapi status")

      with subtest("LAPI and the existing metrics listener are loopback-only"):
          listeners = [
              line.split()[3] for line in choir.succeed("ss -Hltnp").splitlines()
              if '"crowdsec"' in line
          ]
          assert sorted(listeners) == ["127.0.0.1:6060", "127.0.0.1:8095"], listeners

      with subtest("the real SOC alarm can query local decisions inside its sandbox"):
          choir.succeed("systemctl start soc-alarm-bans.service")
          choir.succeed("journalctl -b -u soc-alarm-bans.service -o cat | grep -Fx 'bans: clean'")

      source = "journalctl-_SYSTEMD_UNIT=sshd.service"

      def metric(name: str, labels: dict[str, str], minimum: int = 0) -> int:
          matches = (f'{label}="{value}"' for label, value in labels.items())
          checks = " && ".join(f"index($0, {json.dumps(match)})" for match in matches)
          program = f'index($0, "{name}{{") == 1 && {checks} {{ total += $NF }} END {{ print total + 0; exit(total < {minimum}) }}'
          command = "set -o pipefail; curl -fsS http://127.0.0.1:6060/metrics | awk " + shlex.quote(program)
          return int(choir.wait_until_succeeds(command, timeout=30).strip())

      def failed_ssh(address):
          choir.succeed(f"ip addr add {address}/32 dev lo")
          choir.fail(
              f"ssh -F /dev/null -n -b {address} -o BatchMode=yes -o ConnectTimeout=5 "
              "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
              "crowdsec-fixture-unknown@127.0.0.1 true"
          )
          choir.wait_until_succeeds(
              "journalctl -b _SYSTEMD_UNIT=sshd.service -o cat | grep -F "
              + shlex.quote(f"Invalid user crowdsec-fixture-unknown from {address}"),
              timeout=15,
          )

      with subtest("the SSH journal source parses both clients and whitelists only the tailnet client"):
          read_labels = {"source": source}
          parse_labels = {"source": source, "name": "crowdsecurity/sshd-logs"}
          whitelist_labels = {"source": source, "name": "local/never-ban-own-networks", "reason": "own networks"}
          read_before = metric("cs_journalctlsource_hits_total", read_labels)
          parsed_before = metric("cs_node_hits_ok_total", parse_labels)
          allowed_before = metric("cs_node_wl_hits_ok_total", whitelist_labels)
          failed_ssh("192.0.2.41")
          read_after = metric("cs_journalctlsource_hits_total", read_labels, read_before + 1)
          parsed_after = metric("cs_node_hits_ok_total", parse_labels, parsed_before + 1)
          assert metric("cs_node_wl_hits_ok_total", whitelist_labels) == allowed_before

          failed_ssh("100.64.0.41")
          metric("cs_journalctlsource_hits_total", read_labels, read_after + 1)
          metric("cs_node_hits_ok_total", parse_labels, parsed_after + 1)
          metric("cs_node_wl_hits_ok_total", whitelist_labels, allowed_before + 1)
          whitelist_log = choir.wait_until_succeeds(
              "journalctl -b -u crowdsec.service -o cat | grep -F 'is whitelisted by CIDR'",
              timeout=15,
          )
          assert "Event from [100.64.0.41]" in whitelist_log, whitelist_log
          assert "Event from [192.0.2.41]" not in whitelist_log, whitelist_log

      with subtest("CAPI is disabled and the console is unenrolled"):
          status, output = choir.execute("${cscli} capi status 2>&1")
          assert status != 0 and (
              "no configuration for Central API (CAPI)" in output
              or "the Central API (CAPI) must be configured" in output
          ), output
          console_status = json.loads(choir.succeed("${cscli} console status -o json"))
          for key in ("registered", "authenticated", "enrolled", "decision_management"):
              assert console_status["console"][key] is False, console_status
          assert console_status["sharing_options"]
          assert all(value is False for value in console_status["sharing_options"].values()), console_status
          journal = choir.succeed("journalctl -b -u crowdsec.service -u crowdsec-setup.service -o cat")
          assert "push and pull to Central API disabled" in journal, journal
          assert "Start push to CrowdSec Central API" not in journal, journal
          assert "Start pull from CrowdSec Central API" not in journal, journal
          assert "Enrolling to the online console" not in journal, journal
          mirror_journal = choir.succeed("journalctl -b -u crowdsec-hub-fixture.service -o cat")
          assert "/unexpected-capi/" not in mirror_journal, mirror_journal
    '';
}
