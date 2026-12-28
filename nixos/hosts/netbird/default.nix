# The VM that serves netbird.holderhub.net.
{
  imports = [
    ../../modules
    ../../modules/lightsail.nix
    ./stacks.nix
  ];

  networking.hostName = "netbird";
  sops.defaultSopsFile = ../../secrets/netbird.yaml;

  cloud.monitoring = {
    enable = true;
    # At this one address, which only CrowdSec shares (stacks/ingress).
    scrape.traefik = "172.30.254.2:8083";
  };

  cloud.nightly = {
    # After authentik's and ip-valet's runs.
    startAt = "05:30 America/New_York";
    repo = "ssh://u651803-sub3@u651803-sub3.your-storagebox.de:23/./borg";
    knownHost = "[u651803-sub3.your-storagebox.de]:23 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICf9svRenC/PLKIL9nk6K/pxQgoiFC41wTNvoIncOxs";
  };

  # The release it was first installed with. Never changes.
  system.stateVersion = "26.11";
}
