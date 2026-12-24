# The test VM's system: enough to boot, answer SSH and be measured. It holds
# no secret and no data.
{
  inputs,
  lib,
  modulesPath,
  ...
}:
let
  keys = "${inputs.ssh-pubkeys}/current-workstations";
in
{
  imports = [
    inputs.disko.nixosModules.disko
    "${modulesPath}/profiles/minimal.nix"
  ];

  nixpkgs.hostPlatform = "x86_64-linux";

  # Boots from BIOS and from UEFI: Lightsail does not document which one its
  # VMs use. disko points GRUB at the disk with the BIOS boot partition.
  disko.devices.disk.main = {
    type = "disk";
    content = {
      type = "gpt";
      partitions = {
        bios = {
          priority = 1;
          size = "1M";
          type = "EF02";
        };
        esp = {
          size = "512M";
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
  };

  # Disk and network on Nitro (nvme, ena) and on Xen.
  boot.initrd.availableKernelModules = [
    "nvme"
    "ena"
    "xen_blkfront"
    "xen_netfront"
  ];

  # As the VMs Ansible manages have it.
  swapDevices = [
    {
      device = "/swapfile";
      size = 2048;
    }
  ];

  networking = {
    hostName = "nixos-test";
    useNetworkd = true;
    useDHCP = true;
  };

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      # install.sh checks the new system as root, with a key it makes for the
      # run and removes at the end.
      PermitRootLogin = "prohibit-password";
    };
  };

  users.mutableUsers = false;
  users.groups.admin.gid = 1500;
  users.users.admin = {
    isNormalUser = true;
    uid = 1500;
    group = "admin";
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keyFiles = map (name: "${keys}/${name}") (
      lib.filter (lib.hasSuffix ".pub") (lib.attrNames (builtins.readDir keys))
    );
  };
  security.sudo.wheelNeedsPassword = false;

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  system.stateVersion = "26.11";
}
