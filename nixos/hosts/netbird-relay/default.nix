# The VM at OVH, NetBird's relay (relay.nix). Terraform manages its DNS records
# alone (terraform/main.tf).
{
  imports = [
    ../../modules
    ../../modules/ovh.nix
    ./relay.nix
  ];

  networking.hostName = "netbird-relay";
  sops.defaultSopsFile = ../../secrets/netbird-relay.yaml;

  # With the IPv4 address, which DHCP gives, in terraform/main.tf too.
  cloud.ovh = {
    ipv6 = "2604:2dc0:101:200::1ade";
    ipv6Gateway = "2604:2dc0:101:200::1";
  };

  cloud.monitoring = {
    enable = true;
    scrape.netbird-relay = "127.0.0.1:9090";
  };

  cloud.nightly = {
    # After the other VMs' runs.
    startAt = "06:00 America/New_York";
    # Nothing here is worth keeping: a lost relay is installed again.
    repo = null;
  };

  # The release it was first installed with. Never changes.
  system.stateVersion = "26.11";
}
