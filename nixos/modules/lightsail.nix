# A Lightsail VM's hardware: its system disk, how it boots, its network.
{ inputs, ... }:
{
  imports = [ inputs.disko.nixosModules.disko ];

  # The system disk, partitioned once, at the install (install.sh). The data
  # disk is not named here, and Terraform attaches it only after the install,
  # so nothing here can touch it. The name is the installer's: afterwards the
  # filesystems mount by label, and only an update of GRUB itself writes to
  # the disk again.
  #
  # Lightsail boots its VMs through BIOS today. The EFI partition holds the
  # kernels, and lets the same disk boot through UEFI should that change.
  disko.devices.disk.main = {
    type = "disk";
    device = "/dev/nvme0n1";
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
  boot.initrd.availableKernelModules = [
    "nvme"
    "ena"
  ];

  # Room for a deployment's evaluation (about 1 GB) beside the stacks on a
  # 2 GB VM. Used only when memory runs short.
  swapDevices = [
    {
      device = "/swapfile";
      size = 4096;
    }
  ];
  boot.kernel.sysctl."vm.swappiness" = 10;

  networking = {
    useNetworkd = true;
    useDHCP = false;
  };
  systemd.network.networks."10-lightsail" = {
    # The one physical interface, never a container's.
    matchConfig = {
      Type = "ether";
      Kind = "!*";
    };
    networkConfig = {
      DHCP = "yes";
      # Docker turns on IPv6 forwarding, and networkd then stops listening to
      # router advertisements unless told to: the VM would lose its IPv6
      # route.
      IPv6AcceptRA = true;
    };
    linkConfig.RequiredForOnline = "routable";
  };
}
