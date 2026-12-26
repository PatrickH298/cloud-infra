# What a VM at OVH has beside the rest (default.nix): its disk, its hardware,
# its network, the agent OVH talks to. It has one disk, so /srv is a directory
# on it, and an install erases everything (README.md, "The VM at OVH").
{ config, lib, ... }:
let
  cfg = config.cloud.ovh;
in
{
  imports = [ ./system-disk.nix ];

  options.cloud.ovh = {
    ipv6 = lib.mkOption {
      type = lib.types.str;
      description = "The VM's one IPv6 address.";
    };
    ipv6Gateway = lib.mkOption { type = lib.types.str; };
  };

  config = {
    # By its place on the virtual controller: in OVH's rescue mode, sda is
    # another disk.
    cloud.systemDisk = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi0-0-0-0";

    boot.initrd.availableKernelModules = [
      "ata_piix"
      "sd_mod"
      "virtio_pci"
      "virtio_scsi"
    ];

    # OVH asks it to hold the file system still while it takes a snapshot or an
    # automated backup. It starts when OVH's channel for it is there.
    services.qemuGuest.enable = true;

    networking = {
      useNetworkd = true;
      useDHCP = false;
    };
    systemd.network.networks."10-ovh" = {
      # The one physical interface, never a container's.
      matchConfig = {
        Type = "ether";
        Kind = "!*";
      };
      # OVH gives the IPv4 address and the name server by DHCP, and announces
      # nothing for IPv6.
      networkConfig = {
        DHCP = "ipv4";
        IPv6AcceptRA = false;
      };
      address = [ "${cfg.ipv6}/128" ];
      routes = [
        {
          Gateway = cfg.ipv6Gateway;
          # An address without a network has its gateway outside of it.
          GatewayOnLink = true;
        }
      ];
      linkConfig.RequiredForOnline = "routable";
    };
  };
}
