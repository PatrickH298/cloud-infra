# The ip-valet VM, serving bytebandit.holderhub.net. Terraform and this flake
# call it ip-valet; its own name, and its backups', is bytebandit.
{
  imports = [
    ../../modules
    ../../modules/lightsail.nix
    ./stacks.nix
  ];

  networking.hostName = "bytebandit";
  services.comin.hostname = "ip-valet";
  sops.defaultSopsFile = ../../secrets/ip-valet.yaml;

  # The repository and the archives' names Ansible used: the old archives stay
  # in the count, and restore the same way.
  cloud.nightly = {
    repo = "ssh://u651803-sub8@u651803-sub8.your-storagebox.de:23/./borg";
    knownHost = "[u651803-sub8.your-storagebox.de]:23 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICf9svRenC/PLKIL9nk6K/pxQgoiFC41wTNvoIncOxs";
  };

  # The release it was first installed with. Never changes.
  system.stateVersion = "26.11";
}
