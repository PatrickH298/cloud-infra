# The data disk: the only thing on a VM that survives a rebuild, and what the
# nightly run backs up. Databases, Docker's volumes, the secrets' key and the
# files the stacks read their secrets from are all on it.
#
# Nothing here formats it. A new VM's empty disk gets its filesystem by hand
# (README.md, "A new VM").
{ config, lib, ... }:
let
  docker = config.virtualisation.docker.enable;
in
{
  fileSystems = import ./data-disk-mounts.nix { inherit lib docker; };

  # Without the disk, Docker would start with empty volumes on the system
  # disk, and the stacks would write their state there.
  systemd.services.docker = lib.mkIf docker {
    unitConfig.RequiresMountsFor = [
      "/srv"
      "/var/lib/docker/volumes"
    ];
  };
}
