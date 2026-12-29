# The authentik VM, serving auth.holderhub.net.
{
  imports = [
    ../../modules
    ../../modules/lightsail.nix
    ./stacks.nix
  ];

  networking.hostName = "authentik";
  sops.defaultSopsFile = ../../secrets/authentik.yaml;

  cloud.monitoring = {
    enable = true;
    # At this one address, which only CrowdSec shares (stacks/ingress).
    scrape.traefik = "172.30.254.2:8083";
  };

  cloud.nightly = {
    # Before the other VMs' run: ip-valet signs people in through authentik,
    # so authentik is up again before ip-valet's stacks start.
    startAt = "04:30 America/New_York";
    # The repository and the archives' names Ansible used: the old archives
    # stay in the count, and restore the same way.
    repo = "ssh://u651803-sub9@u651803-sub9.your-storagebox.de:23/./borg";
    knownHost = "[u651803-sub9.your-storagebox.de]:23 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICf9svRenC/PLKIL9nk6K/pxQgoiFC41wTNvoIncOxs";
  };

  # The release it was first installed with. Never changes.
  system.stateVersion = "26.11";
}
