# What a VM on Lightsail has beside the rest (default.nix): its disks, its
# hardware, its network.
{
  imports = [
    ./data-disk.nix
    ./system-disk.nix
  ];

  # The data disk is not named here, and Terraform attaches it only after the
  # install, so nothing here can touch it.
  cloud.systemDisk = "/dev/nvme0n1";

  boot.initrd.availableKernelModules = [
    "nvme"
    "ena"
  ];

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
