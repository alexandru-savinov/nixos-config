# A directory for the sancta account on the build volume, for bulky files that
# should not fill the root disk.
#
# It must only ever be made on the mounted volume. The mount is `nofail`, so
# boot continues without it, and a plain systemd.tmpfiles rule would then make
# the directory on the root disk, under the mount point. The rule is therefore
# not in /etc/tmpfiles.d, where every boot and switch applies it, but in its
# own file, which one unit applies after checking the mount.
#
# - Volume present at boot: the unit waits for the mount job, then runs.
# - Volume late: the mount unit wants this one, so it runs after the mount.
# - Volume missing: the condition is false and the unit is skipped, not failed.
#   The wait is bounded by the mount's device timeout. `after` only orders; the
#   unit never pulls the mount in.
#
# The volume itself is plain ext4 (no LUKS): it does not give the protection
# of the soul volume.
{ config, utils, ... }:
let
  volume = "/mnt/sancta-build-volume";
  mountUnit = "${utils.escapeSystemdPath volume}.mount";
  # Not recursive, no cleanup age; an existing directory only gets this owner
  # and mode. tmpfiles does not follow a symlink at this path.
  rules = builtins.toFile "sancta-archive-dir.conf" ''
    d ${volume}/sancta-archive 0750 sancta sancta -
  '';
in
{
  systemd.services.sancta-archive-dir = {
    description = "Directory for the sancta account on the mounted build volume";
    after = [ mountUnit ];
    wantedBy = [ "multi-user.target" mountUnit ];
    unitConfig.ConditionPathIsMountPoint = volume;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${config.systemd.package}/bin/systemd-tmpfiles --create ${rules}";
    };
  };
}
