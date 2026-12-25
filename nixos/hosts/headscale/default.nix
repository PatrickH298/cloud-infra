# The VM that serves netbird.holderhub.net. Terraform and Lightsail call it
# headscale, after what it ran until December 2026: its disk and its address
# are named after it, so another name would replace them
# (terraform/main.tf).
{
  imports = [
    ../../modules
    ../../modules/lightsail.nix
    ./stacks.nix
  ];

  networking.hostName = "netbird";
  # comin looks up the configuration under the VM's name in flake.nix.
  services.comin.hostname = "headscale";
  sops.defaultSopsFile = ../../secrets/headscale.yaml;

  cloud.nightly = {
    # After authentik's and ip-valet's runs.
    startAt = "05:30 America/New_York";
    # Headscale's archives are in it too, under headscale-: nothing deletes
    # those.
    repo = "ssh://u651803-sub3@u651803-sub3.your-storagebox.de:23/./borg";
    knownHost = "[u651803-sub3.your-storagebox.de]:23 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICf9svRenC/PLKIL9nk6K/pxQgoiFC41wTNvoIncOxs";
  };

  # The release it was first installed with. Never changes.
  system.stateVersion = "26.11";
}
