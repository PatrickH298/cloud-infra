# What every cloud VM has. A host (hosts/) adds its name, its secrets file and
# its stacks.
{
  imports = [
    ./alerts.nix
    ./base.nix
    ./data-disk.nix
    ./deploy.nix
    ./docker.nix
    ./lightsail.nix
    ./nightly.nix
    ./secrets.nix
    ./stacks.nix
  ];
}
