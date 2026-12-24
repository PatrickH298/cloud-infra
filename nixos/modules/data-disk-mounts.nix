# Apart from data-disk.nix because the VM test needs them too: a test VM
# ignores the system's own fileSystems.
{ lib, docker }:
{
  "/srv" = {
    device = "/dev/disk/by-label/srv-data";
    fsType = "ext4";
    options = [
      "noatime"
      # A missing disk must not keep SSH from starting.
      "nofail"
      "x-systemd.device-timeout=90s"
    ];
  };
}
// lib.optionalAttrs docker {
  # Docker's named volumes (certificates, CrowdSec's database) are state, so
  # they live on the data disk. The rest of /var/lib/docker comes back by
  # itself.
  "/var/lib/docker/volumes" = {
    device = "/srv/docker/volumes";
    fsType = "none";
    options = [
      "bind"
      "nofail"
      "x-systemd.requires-mounts-for=/srv"
    ];
  };
}
