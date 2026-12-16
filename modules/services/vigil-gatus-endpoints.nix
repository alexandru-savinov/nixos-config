# Read-only Gatus views of the existing public Vigil contracts. No extra probes
# or alerts: each endpoint reads one completed, freshness-checked snapshot.
{ lib }:
{ group, address, directory, port ? 8747 }:
let
  schema = import ./vigil-schema.nix { inherit lib; };
  files = builtins.filter (name: lib.hasSuffix ".toml" name) (builtins.attrNames (builtins.readDir directory));
  contracts = map (name: schema.parse (directory + "/${name}")) files;
  labels = {
    advisory-clean = "HA advisories: none applies";
    advisory-ok = "HA advisory check ran";
    advisory-unit = "HA advisory check unit succeeded";
    build-volume = "Build volume mounted";
    channel = "Telegram channel";
    choir-host = "Choir reachable";
    choir-tick = "Choir monitoring freshness";
    disk-root = "Root disk capacity";
    doctrine-guard = "Doctrine guard last run";
    galeria = "Gallery HTTP";
    ha-alive = "Home Assistant local HTTP";
    ha-served = "Home Assistant tailnet HTTP";
    membrana = "Membrane listener";
    rpi5-advisory-clean = "rpi5 HA advisories: none applies";
    rpi5-advisory-ok = "rpi5 HA advisory check ran";
    rpi5-advisory-unit = "rpi5 HA advisory check unit succeeded";
    rpi5-host = "rpi5 reachable";
    rpi5-tick = "rpi5 monitoring freshness";
    soul-mirror = "Soul backup freshness";
    soul-mirror-pull = "Soul backup pull freshness";
    soul-mirror-staleness = "Soul backup archive freshness";
    tailscaled = "Tailscale service";
  };
in
lib.listToAttrs (map
  (contract: {
    name = "${group}-vigil-${contract.nume}";
    value = {
      # A contract's static `label` (e.g. a coverage note) rides in the tile name.
      name = "Vigil: ${labels.${contract.nume} or contract.nume}${lib.optionalString (contract ? label) " [${contract.label}]"}";
      inherit group;
      url = "http://${address}:${toString port}/checks/${contract.nume}";
      interval = "1m";
      # Failed equality conditions retain the resolved diagnostic in Gatus 5.31.
      conditions = [ "[STATUS] == 200" "[BODY].stare == verde" "[BODY].detail == ok" ];
    };
  })
  contracts)
