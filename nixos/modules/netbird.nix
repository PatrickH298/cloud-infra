# The VM as a device in NetBird's private network (stacks/netbird), so that it
# can send its logs and metrics to Nexus (monitoring.nix), and for nothing
# else. Joined once, by hand (README.md, "Logs and metrics").
#
# netbird is a device of the network whose server it runs: until that server is
# up, its client tries again, like any other.
{ config, lib, ... }:
let
  inherit (config.services.netbird.clients.netbird) interface;
in
{
  config = lib.mkIf config.cloud.monitoring.enable {
    services.netbird.clients.netbird = {
      # No port open for it: this side calls Nexus, whose own is, and where
      # that fails there is the relay.
      port = 51820;
      openFirewall = false;
      openInternalFirewall = false;
      interface = "wt0";
      # Applied at every start.
      config = {
        # Here rather than given to `netbird up`: until the VM joins, the
        # client would keep asking NetBird's own public server.
        ManagementURL = {
          Scheme = "https";
          Host = "netbird.holderhub.net:443";
        };
        DisableDNS = true;
        DisableFirewall = false;
        DisableClientRoutes = true;
        DisableServerRoutes = true;
        # NetBird's own SSH server, which the client turns on when its
        # configuration does not mention it.
        ServerSSHAllowed = false;
      };
    };

    # Nothing comes in over NetBird but answers, whatever its policies say. In
    # mangle, because that is before NetBird's own rules, which accept what a
    # policy allows, and before Docker sends a published port to its container.
    networking.firewall.extraCommands = ''
      ip46tables -t mangle -N cloud-netbird 2>/dev/null || true
      ip46tables -t mangle -F cloud-netbird
      ip46tables -t mangle -A cloud-netbird -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
      ip46tables -t mangle -A cloud-netbird -j DROP
      ip46tables -t mangle -D PREROUTING -i ${interface} -j cloud-netbird 2>/dev/null || true
      ip46tables -t mangle -I PREROUTING -i ${interface} -j cloud-netbird
    '';
  };
}
