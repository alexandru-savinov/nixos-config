{ lib, evalConfig, shouldFail, self }:
let
  schema = import ../modules/services/vigil-schema.nix { inherit lib; };
  fixtures = builtins.fromJSON (builtins.readFile ../pkgs/vigil/schema-fixtures.json);
  base = {
    services.vigil = {
      enable = true;
      contractsDirs = [ ../hosts/rpi5-full/vigil-contracts "/run/vigil-contracts" ];
      expectedContracts = 13;
      expectedRuntimeContracts = 3;
      listenAddress = "100.106.93.87";
      telegramEnvFile = "/run/agenix/telegram";
      hassTokenFile = "/run/custom-ha-token";
      hassUrl = "http://127.0.0.1:8123";
    };
  };
  modules = [ ../modules/services/vigil.nix base ];
  fixtureModules = directory: count: modules ++ [{
    services.vigil = {
      contractsDirs = lib.mkForce [ directory ];
      expectedContracts = lib.mkForce count;
      expectedRuntimeContracts = lib.mkForce 0;
      telegramEnvFile = lib.mkForce null;
    };
  }];
  config = evalConfig { inherit modules; };
  rowOnly = evalConfig { modules = fixtureModules ./fixtures/vigil/row-only 1; };
  service = config.systemd.services.vigil;
  failure = config.systemd.services.vigil-failed;
  tick = config.systemd.services."vigil-tick@";
  socket = config.systemd.sockets.vigil-tick;
  timer = config.systemd.timers.vigil;
  checks = {
    row-only = builtins.seq rowOnly.system.build.toplevel.drvPath
      (rowOnly.systemd.services.vigil.environment.VIGIL_SAY == "0"
        && !(rowOnly.systemd.services.vigil.serviceConfig ? EnvironmentFile));
    schema-parity = lib.all
      (fixture:
        (builtins.tryEval (builtins.deepSeq (schema.parseSource fixture.name fixture.source) true)).success == (fixture.evalAccept or fixture.accept)
      )
      fixtures;
    evaluation = builtins.seq config.system.build.toplevel.drvPath true;
    user = config.users.users.vigil.isSystemUser && config.users.users.vigil.group == "vigil";
    no-journal-grant = config.users.users.vigil.extraGroups == [ ];
    package-installed = lib.any (package: (package.pname or "") == "vigil") config.environment.systemPackages;
    public-runtime-count = lib.hasSuffix "--expect 16" service.serviceConfig.ExecStart;
    mandatory-public-build-gate = lib.hasInfix
      (builtins.unsafeDiscardStringContext "${config.system.build.vigilContracts}/1")
      service.serviceConfig.ExecStart;
    runtime-path-not-imported = builtins.isString (builtins.elemAt config.services.vigil.contractsDirs 1);
    user-and-state = service.serviceConfig.User == "vigil" && service.serviceConfig.StateDirectory == "vigil";
    result-codes = service.serviceConfig.SuccessExitStatus == "1 2";
    stop-post = lib.hasSuffix "/bin/vigil tick write" service.serviceConfig.ExecStopPost;
    deadlines = service.serviceConfig.TimeoutStartSec == "4min30s" && failure.serviceConfig.TimeoutStartSec == "30s";
    failure-unprivileged = failure.serviceConfig.User == "vigil" && failure.serviceConfig.StateDirectory == "vigil";
    failure-environment = lib.all (key: failure.environment.${key} == service.environment.${key})
      [ "VIGIL_BIN" "VIGIL_SYSTEMCTL" "VIGIL_CMD_ALLOW" "VIGIL_SAY" "HASS_URL" "VIGIL_HASS_TOKEN_FILE" ]
    && failure.serviceConfig.EnvironmentFile == service.serviceConfig.EnvironmentFile;
    failure-complete-event = lib.hasSuffix "/bin/vigil failed" failure.serviceConfig.ExecStart;
    timer-enabled = timer.wantedBy == [ "timers.target" ] && timer.timerConfig.OnBootSec == "2min";
    socket-enabled = socket.wantedBy == [ "sockets.target" ];
    socket-bind = socket.socketConfig.ListenStream == "100.106.93.87:8747" && socket.socketConfig.FreeBind && socket.socketConfig.Accept;
    socket-acl = socket.socketConfig.IPAddressAllow == [ "100.64.0.0/10" "fd7a:115c:a1e0::/48" ] && socket.socketConfig.IPAddressDeny == "any";
    socket-ordering = builtins.elem "tailscaled.service" socket.after && builtins.elem "tailscaled.service" socket.wants
      && socket.unitConfig.DefaultDependencies == false && builtins.elem "shutdown.target" socket.conflicts;
    tick-read-only = tick.environment.STATE_DIRECTORY == "/var/lib/vigil" && !(tick.serviceConfig ? StateDirectory) && tick.serviceConfig.ProtectSystem == "strict";
    tick-secrets-inaccessible = lib.all (path: builtins.elem path tick.serviceConfig.InaccessiblePaths)
      [ "-/run/agenix" "-/run/agenix.d" "-/run/agenix/telegram" "-/run/custom-ha-token" "-/run/vigil-contracts" ];
    tick-no-credentials = !(tick.serviceConfig ? EnvironmentFile) && !(tick.environment ? VIGIL_HASS_TOKEN_FILE);
    checker-token-access = !(service.serviceConfig ? InaccessiblePaths) && service.environment.VIGIL_HASS_TOKEN_FILE == "/run/custom-ha-token";
    tick-protocol = tick.serviceConfig.StandardInput == "socket" && tick.serviceConfig.StandardOutput == "socket" && tick.serviceConfig.StandardError == "journal";
    state-parent = builtins.elem "d /var/lib/vigil 0755 vigil vigil -" config.systemd.tmpfiles.rules;
    ack-permissions = builtins.elem "d /var/lib/vigil/ack 0775 vigil users -" config.systemd.tmpfiles.rules;
    public-dashboard-allowlist = builtins.fromJSON service.environment.VIGIL_PUBLIC_NAMES ==
      [ "advisory-clean" "advisory-ok" "advisory-unit" "aspirator-robot" "aspirator-scripts" "channel" "choir-host" "choir-tick" "ha-alive" "ha-served" "soul-mirror-pull" "soul-mirror-staleness" "tailscaled" ]
      && tick.environment.VIGIL_PUBLIC_NAMES == service.environment.VIGIL_PUBLIC_NAMES;
    # The advisory-check stamps: rpi5 ages them locally (public, so its tick
    # socket publishes the verdicts), and choir reads those verdicts through the
    # existing peer http check on rpi5's tick port.
    rpi5-advisory-stamps =
      let
        rpi5 = self.nixosConfigurations.rpi5-full.config;
        choir = self.nixosConfigurations.sancta-choir.config;
        unit = rpi5.systemd.services.advisory-check.serviceConfig;
        local = name: schema.parse (../hosts/rpi5-full/vigil-contracts + "/${name}.toml");
        mirror = name: schema.parse (../hosts/sancta-choir/vigil-contracts + "/rpi5-${name}.toml");
        rpi5Names = builtins.fromJSON rpi5.systemd.services.vigil.environment.VIGIL_PUBLIC_NAMES;
        choirNames = builtins.fromJSON choir.systemd.services.vigil.environment.VIGIL_PUBLIC_NAMES;
        endpoints = rpi5.services.gatus-tailscale.endpoints;
        first = rpi5.systemd.services.advisory-check-boot-run or { };
        checkStamp = name:
          let c = local name; m = mirror name; in
          c.nume == name && c.verifica == "age" && c.prag == "26h" && c.picat_dupa == 2
          # The stamp lives in the unit's own state directory.
          && c.tinta == "/var/lib/${unit.StateDirectory}/${name}"
          && c.nivel == "nota"
          && builtins.elem name rpi5Names
          && m.nume == "rpi5-${name}" && m.verifica == "http" && m.peer == true
          && m.tinta == "http://${rpi5.services.vigil.listenAddress}:${toString rpi5.services.vigil.tickPort}/checks/${name}"
          && m.astept == { status = 200; body = "^\\{\"nume\":\"${name}\",\"stare\":\"verde\","; }
          && m.picat_dupa == 2 && m.nivel == "incident"
          && builtins.elem m.nume choirNames
          && lib.hasSuffix "/checks/${name}" endpoints."rpi5-vigil-${name}".url
          && lib.hasSuffix "/checks/rpi5-${name}" endpoints."choir-vigil-rpi5-${name}".url;
      in
      checkStamp "advisory-ok" && checkStamp "advisory-clean"
      # The reader rule: the unit's last result and age, whatever status.json says.
      && (
        let u = local "advisory-unit"; m = mirror "advisory-unit"; in
        u.verifica == "age" && u.tinta == "unit:advisory-check.service" && u.prag == "26h"
        && u.picat_dupa == 4 && u.nivel == "nota" && builtins.elem "advisory-unit" rpi5Names
        && m.verifica == "http" && m.peer == true && m.picat_dupa == 4 && m.nivel == "incident"
        && lib.hasSuffix "/checks/advisory-unit" m.tinta && builtins.elem m.nume choirNames
        && endpoints ? rpi5-vigil-advisory-unit && endpoints ? choir-vigil-rpi5-advisory-unit
      )
      && rpi5.services.vigil.expectedContracts == 13
      && lib.hasSuffix "--expect 15" rpi5.systemd.services.vigil.serviceConfig.ExecStart
      # Every boot: one real run, so advisory-unit has a result in this boot
      # (systemd keeps a unit's last result in memory only); never a seeded stamp.
      && first.wantedBy or [ ] == [ "multi-user.target" ]
      && !(first.unitConfig or { } ? ConditionPathExists)
      && !(rpi5.systemd.services ? advisory-check-first-run)
      # Once per boot, not once per switch: it stays active after its start, so a
      # switch does not start advisory-check again (and spend its start limit).
      && (first.serviceConfig.RemainAfterExit or false) == true
      && (first.serviceConfig.Type or null) == "oneshot"
      && builtins.match "/nix/store/[^ ]+/bin/systemctl start --no-block advisory-check[.]service"
        (toString (first.serviceConfig.ExecStart or "")) != null;
    # The advisory mirrors add no listener: rpi5's tick socket stays bound to its
    # tailnet address with the tailnet-only ACL, 8747 is not opened in the
    # firewall (only tailscale0 and lo are trusted), and the Tailscale Serve
    # allowlist is unchanged.
    rpi5-advisory-no-listener-change =
      let
        rpi5 = self.nixosConfigurations.rpi5-full.config;
        sock = rpi5.systemd.sockets.vigil-tick.socketConfig;
        fw = rpi5.networking.firewall;
        serve = rpi5.systemd.services.rpi5-serve-allowlist.environment;
      in
      sock.ListenStream == "100.106.93.87:8747"
      && sock.IPAddressAllow == [ "100.64.0.0/10" "fd7a:115c:a1e0::/48" ] && sock.IPAddressDeny == "any"
      && !(builtins.elem 8747 fw.allowedTCPPorts)
      && lib.all (r: r.from > 8747 || r.to < 8747) fw.allowedTCPPortRanges
      && lib.all (i: !(builtins.elem 8747 (i.allowedTCPPorts or [ ]))) (builtins.attrValues fw.interfaces)
      && fw.trustedInterfaces == [ "tailscale0" "lo" ]
      && serve.ALLOWED_PORTS == "[3001,5678,8123]" && serve.ALLOWED_SERVICES == "[]";
    rpi5-soul-mirror-staleness =
      let
        rpi5 = self.nixosConfigurations.rpi5-full.config;
        contract = schema.parse ../hosts/rpi5-full/vigil-contracts/soul-mirror-staleness.toml;
        vigil = rpi5.systemd.services.vigil;
        endpoint = rpi5.services.gatus-tailscale.endpoints.rpi5-vigil-soul-mirror-staleness;
      in
      contract.nume == "soul-mirror-staleness"
      && contract.tinta == "/var/lib/soul-mirror-staleness/newest-archive"
      && contract.verifica == "age" && contract.prag == "8d" && contract.picat_dupa == 2
      && contract.nivel == "incident"
      && builtins.elem contract.nume (builtins.fromJSON vigil.environment.VIGIL_PUBLIC_NAMES)
      && lib.hasSuffix "--expect 15" vigil.serviceConfig.ExecStart
      && lib.hasSuffix "/checks/soul-mirror-staleness" endpoint.url;
    rpi5-soul-mirror-staleness-marker =
      let
        rpi5 = self.nixosConfigurations.rpi5-full.config;
        staleness = rpi5.systemd.services.soul-mirror-staleness.serviceConfig;
        script = staleness.ExecStart.drvAttrs.text;
      in
      staleness.StateDirectory == "soul-mirror-staleness"
      && staleness.StateDirectoryMode == "0755"
      && lib.hasInfix ''MARKER="$STATE_DIRECTORY/newest-archive"'' script
      && lib.hasInfix ''/bin/chmod 0644 "$TMP_MARKER"'' script
      && lib.hasInfix ''/bin/touch "$@" "$TMP_MARKER"'' script
      && lib.hasInfix ''publish_marker -r "$NEWEST"'' script
      && lib.hasInfix "publish_marker -d @1" script
      && staleness.ReadWritePaths == [ "-/var/lib/soul-mirror" ]
      && lib.hasInfix ''/bin/mv -fT -- "$TMP_MARKER" "$MARKER"'' script
      && rpi5.systemd.services.soul-mirror-pull.onSuccess == [ "soul-mirror-staleness.service" ]
      && builtins.elem "soul-mirror-pull.service" rpi5.systemd.services.soul-mirror-staleness.after
      && lib.hasInfix ''[ "''${MARKER_ONLY:-0}" = 1 ] && exit 0'' script
      && lib.hasInfix "/bin/flock 8" script
      && rpi5.systemd.services.soul-mirror-staleness.restartIfChanged == false
      && lib.hasInfix ''if [ "''${MARKER_ONLY:-0}" = 1 ] && [ -e "$MARKER" ]; then'' script
      && (
        let seed = rpi5.systemd.services.soul-mirror-staleness-seed; in
        seed.wantedBy == [ "multi-user.target" ]
        && seed.unitConfig.ConditionPathExists == "!/var/lib/soul-mirror-staleness/newest-archive"
        && seed.environment.MARKER_ONLY == "1"
        && seed.serviceConfig.ExecStart == staleness.ExecStart
        && seed.serviceConfig.StateDirectory == "soul-mirror-staleness"
      );
    dashboard-endpoints =
      let
        endpoints = (import ../modules/services/vigil-gatus-endpoints.nix { inherit lib; }) {
          group = "choir";
          address = "100.94.191.54";
          directory = ../hosts/sancta-choir/vigil-contracts;
        };
      in
      builtins.length (builtins.attrNames endpoints) == 20
      && endpoints ? choir-vigil-rpi5-advisory-ok
      && endpoints ? choir-vigil-rpi5-advisory-clean
      && endpoints ? choir-vigil-doctrine-guard
      && endpoints ? choir-vigil-soc-page
      # The SOC alarms reach the rpi5 dashboard as rows only (no `alerts`,
      # checked for every endpoint below): vigil stays their only voice.
      && endpoints ? choir-vigil-soc-audit
      && endpoints ? choir-vigil-soc-audit-deadman
      && endpoints ? choir-vigil-soc-audit-coverage-gap
      && endpoints ? choir-vigil-soc-audit-retention
      && endpoints ? choir-vigil-soc-bans
      && endpoints ? choir-vigil-soc-bans-health
      && endpoints.choir-vigil-galeria.url == "http://100.94.191.54:8747/checks/galeria"
      && builtins.elem "[BODY].detail == ok" endpoints.choir-vigil-galeria.conditions
      && lib.all (endpoint: !(endpoint ? alerts)) (builtins.attrValues endpoints);
    # sq085: the studio n8n contract lives in its own directory, watched on
    # choir only while sancta.studio.n8n.enable is on, and shown on the rpi5
    # Gatus dashboard under that SAME flag: both hosts import the shared fact
    # module hosts/sancta-choir/studio-n8n-gate.nix (sancta.studio.n8n.onChoir)
    # instead of rpi5-full cross-evaluating choir. Asserted on the REAL
    # evaluated rpi5-full endpoint map, both ways: gate off (as merged) → map
    # carries no n8n endpoint and exactly the 10 base choir endpoints; gate
    # on (the shared fact flipped on each host) → choir enables n8n and the
    # rpi5 map gains exactly choir-vigil-n8n, never an alert of its own.
    studio-n8n-contract =
      let
        choirBase = self.nixosConfigurations.sancta-choir;
        rpi5Base = self.nixosConfigurations.rpi5-full;
        flip = { sancta.studio.n8n.onChoir = lib.mkForce true; };
        choirOn = choirBase.extendModules {
          modules = [
            flip
            {
              # Stand-in for the future secrets/n8n-encryption-key-choir.age,
              # as in module-eval's studio-n8n-choir; nothing is decrypted.
              age.secrets.n8n-encryption-key-choir.file = lib.mkForce "${self}/secrets/n8n-encryption-key.age";
            }
          ];
        };
        rpi5On = rpi5Base.extendModules { modules = [ flip ]; };
        # rpi5-full must not reach into the sibling host's evaluated config
        # (PR #622 review): the dashboard reads only the shared fact.
        rpi5Source = builtins.readFile ../hosts/rpi5-full/configuration.nix;
        choirNames = endpoints: builtins.filter (lib.hasPrefix "choir-vigil-") (builtins.attrNames endpoints);
        off = rpi5Base.config.services.gatus-tailscale.endpoints;
        on = rpi5On.config.services.gatus-tailscale.endpoints;
        added = lib.subtractLists (builtins.attrNames off) (builtins.attrNames on);
        contract = schema.parse ../hosts/sancta-choir/vigil-contracts-n8n/n8n.toml;
      in
      !(lib.hasInfix "nixosConfigurations.sancta-choir" rpi5Source)
      # one fact, both hosts: off by default on each
      && !choirBase.config.sancta.studio.n8n.onChoir
      && !rpi5Base.config.sancta.studio.n8n.onChoir
      # gate off: the deployed map is unchanged
      && !choirBase.config.sancta.studio.n8n.enable
      && !(off ? choir-vigil-n8n)
      && builtins.length (choirNames off) == 20
      # gate on: the real map gains exactly the n8n endpoint and nothing else
      && choirOn.config.sancta.studio.n8n.enable
      && added == [ "choir-vigil-n8n" ]
      && lib.subtractLists (builtins.attrNames on) (builtins.attrNames off) == [ ]
      && on.choir-vigil-n8n.url == "http://100.94.191.54:8747/checks/n8n"
      && on.choir-vigil-n8n.group == "choir"
      && builtins.elem "[BODY].stare == verde" on.choir-vigil-n8n.conditions
      && !(on.choir-vigil-n8n ? alerts)
      && contract.verifica == "http" && contract.tinta == "http://127.0.0.1:5678/healthz"
      && contract.dimension == "availability";
    no-fabricated-success = lib.all (line: !(lib.hasInfix "last-channel-ok" line)) config.systemd.tmpfiles.rules;
    wrong-public-count = shouldFail "vigil-count" { modules = modules ++ [{ services.vigil.expectedContracts = lib.mkForce 6; }]; };
    wildcard-listener = shouldFail "vigil-listen" { modules = modules ++ [{ services.vigil.listenAddress = lib.mkForce "0.0.0.0"; }]; };
    missing-telegram = shouldFail "vigil-telegram" { modules = modules ++ [{ services.vigil.telegramEnvFile = lib.mkForce null; }]; };
    channel-needs-telegram = shouldFail "vigil-channel" { modules = fixtureModules ./fixtures/vigil/channel 1; };
    hass-needs-token = shouldFail "vigil-hass" { modules = fixtureModules ./fixtures/vigil/hass 1 ++ [{ services.vigil.hassUrl = lib.mkForce null; }]; };
    duplicate-name = shouldFail "vigil-duplicate" { modules = fixtureModules ./fixtures/vigil/duplicate 2; };
  };
  failures = builtins.attrNames (lib.filterAttrs (_: value: !value) checks);
in
if failures == [ ] then true else throw "Vigil module checks failed: ${builtins.toJSON failures}"
