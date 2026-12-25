# The system disk: how it is partitioned, how the VM boots from it, and swap.
{
  config,
  inputs,
  lib,
  ...
}:
{
  imports = [ inputs.disko.nixosModules.disko ];

  options.cloud.systemDisk = lib.mkOption {
    type = lib.types.str;
    description = "The disk the install erases and NixOS boots from.";
  };

  config = {
    # Partitioned once, at the install. Afterwards the filesystems mount by
    # label, and only an update of GRUB itself writes to the disk again.
    #
    # The VMs boot through BIOS today. The EFI partition holds the kernels, and
    # lets the same disk boot through UEFI should that change.
    disko.devices.disk.main = {
      type = "disk";
      device = config.cloud.systemDisk;
      content = {
        type = "gpt";
        partitions = {
          bios = {
            priority = 1;
            size = "1M";
            type = "EF02";
          };
          esp = {
            size = "1G";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
          root = {
            size = "100%";
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/";
            };
          };
        };
      };
    };

    boot.loader.grub = {
      enable = true;
      efiSupport = true;
      efiInstallAsRemovable = true;
      # Each kernel and initrd is a copy on /boot.
      configurationLimit = 8;
    };

    # Room for a deployment's evaluation (about 1 GB) beside the stacks on a
    # 2 GB VM. Used only when memory runs short.
    swapDevices = [
      {
        device = "/swapfile";
        size = 4096;
      }
    ];
    boot.kernel.sysctl."vm.swappiness" = 10;
  };
}
