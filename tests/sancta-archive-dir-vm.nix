# The archive directory exists only on the mounted build volume: a missing
# volume leaves the root disk untouched, a late one still gets the directory.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "sancta-archive-dir";
  globalTimeout = 600;
  nodes.choir = {
    imports = [ ../hosts/sancta-choir/sancta-archive-dir.nix ];
    users.users.sancta = { isSystemUser = true; group = "sancta"; };
    users.users.other = { isNormalUser = true; };
    users.groups.sancta = { };
    virtualisation.emptyDiskImages = [ 64 ];
    # The host's mount options; the label does not exist until the test makes it.
    virtualisation.fileSystems."/mnt/sancta-build-volume" = {
      device = "/dev/disk/by-label/buildvol";
      fsType = "ext4";
      options = [ "nofail" "nodev" "nosuid" "noatime" "x-systemd.device-timeout=10s" ];
    };
    # Same path on the root disk, visible even while the volume is mounted.
    systemd.tmpfiles.rules = [ "d /underlay 0700 root root -" ];
  };
  testScript = ''
    volume = "/mnt/sancta-build-volume"
    archive = f"{volume}/sancta-archive"
    unit = "sancta-archive-dir.service"
    mount = r"mnt-sancta\x2dbuild\x2dvolume.mount"

    def shown(prop):
        return choir.succeed(f"systemctl show {unit} -p {prop} --value").strip()

    def root_disk_is_clean():
        choir.succeed("mount --bind / /underlay")
        choir.fail(f"test -e /underlay{archive}")
        choir.succeed("umount /underlay")

    choir.start()
    choir.wait_for_unit("multi-user.target")

    with subtest("volume missing at boot: skipped, not failed, nothing on the root disk"):
        choir.fail(f"mountpoint -q {volume}")
        assert shown("ConditionResult") == "no", shown("ConditionResult")
        assert shown("ActiveState") == "inactive", shown("ActiveState")
        root_disk_is_clean()
        choir.succeed(f"systemctl start {unit}")
        root_disk_is_clean()

    with subtest("volume mounted late: the mount starts the unit"):
        choir.succeed("mkfs.ext4 -q -L buildvol /dev/vdb", "udevadm trigger --settle /dev/vdb")
        choir.succeed(f"systemctl start '{mount}'")
        choir.wait_until_succeeds(f"test -d {archive}", timeout=30)
        assert choir.succeed(f"stat -c '%a %U:%G' {archive}").strip() == "750 sancta:sancta"
        root_disk_is_clean()

    with subtest("sancta can write there, another account cannot look, the volume stays root's"):
        choir.succeed(f"runuser -u sancta -- touch {archive}/kept")
        choir.fail(f"runuser -u other -- ls {archive}")
        choir.fail(f"runuser -u sancta -- touch {volume}/x")

    with subtest("volume present at boot: made during boot, content kept"):
        choir.succeed(f"mv {archive} {volume}/moved")
        choir.shutdown()
        choir.start()
        choir.wait_for_unit("multi-user.target")
        choir.succeed(f"mountpoint -q {volume}", f"test -d {archive}")
        choir.succeed(f"rmdir {archive}", f"mv {volume}/moved {archive}", f"chmod 0700 {archive}")
        choir.succeed(f"systemctl start {unit}", f"test -e {archive}/kept")
        assert choir.succeed(f"stat -c '%a %U:%G' {archive}").strip() == "750 sancta:sancta"
        root_disk_is_clean()
  '';
}
