# The headscale VM, serving headscale.holderhub.net. It runs no containers:
# Headscale is a NixOS service (headscale.nix).
{
  imports = [
    ../../modules
    ./headscale.nix
  ];

  networking.hostName = "headscale";
  sops.defaultSopsFile = ../../secrets/headscale.yaml;

  cloud.nightly = {
    # After authentik's and ip-valet's runs. Headscale asks authentik for its
    # settings when it starts, so authentik is up again by then.
    startAt = "05:30 America/New_York";
    # subN: the Storage Box sub-account made for this VM (README.md, "A new
    # VM").
    repo = "ssh://u651803-subN@u651803-subN.your-storagebox.de:23/./borg";
    knownHost = "[u651803-subN.your-storagebox.de]:23 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICf9svRenC/PLKIL9nk6K/pxQgoiFC41wTNvoIncOxs";
  };

  # The release it was first installed with. Never changes.
  system.stateVersion = "26.11";
}
