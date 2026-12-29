# What every cloud VM has. A host (hosts/) adds where it runs (lightsail.nix or
# ovh.nix), its name, its secrets file, and its stacks or its service.
{
  imports = [
    ./alerts.nix
    ./base.nix
    ./deploy.nix
    ./docker.nix
    ./monitoring.nix
    ./netbird.nix
    ./nightly.nix
    ./secrets.nix
    ./stacks.nix
  ];
}
