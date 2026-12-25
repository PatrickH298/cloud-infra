# What runs here: the ingress, then NetBird, which joins its network.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.sops) placeholder;
  netbird = ../../stacks/netbird;
in
{
  cloud.stacks.ingress = {
    src = ../../stacks/ingress;
    # One certificate, for netbird.holderhub.net, which Let's Encrypt checks on
    # port 443: no Cloudflare token here. And no limit on how long a request
    # may take: NetBird's devices keep theirs open.
    env = ''
      READ_TIMEOUT=0s
    '';
    # Traefik mounts this directory, and Git keeps no empty one. No site here
    # asks for client certificates.
    files."traefik/client-ca/.keep" = pkgs.emptyFile;
  };

  cloud.stacks.netbird = {
    src = lib.fileset.toSource {
      root = netbird;
      fileset = lib.fileset.unions [
        (netbird + "/compose.yml")
        (netbird + "/config.yaml")
      ];
    };
    after = [ "ingress" ];
    dirs = [
      # The uid the server runs as, which nothing else here has.
      {
        path = "/srv/netbird";
        uid = 1502;
      }
    ];
    # Read by Compose, as root. What each is: stacks/netbird/README.md,
    # "Secrets".
    secrets."/srv/secrets/netbird.env" = {
      uid = 0;
      content = ''
        NB_AUTH_SECRET=${placeholder.netbird-relay-auth-secret}
        NB_STORE_ENCRYPTION_KEY=${placeholder.netbird-store-key}
        NB_IDP_SESSION_COOKIE_ENCRYPTION_KEY=${placeholder.netbird-session-key}
      '';
    };
  };

  # Their own file, because they were made without the key that opens
  # netbird.yaml.
  sops.secrets =
    lib.genAttrs [ "netbird-session-key" "netbird-store-key" ] (_: {
      sopsFile = ../../secrets/netbird-server.yaml;
    })
    // {
      # The relay's VM reads it too (hosts/netbird-relay).
      netbird-relay-auth-secret.sopsFile = ../../secrets/netbird-relay-auth.yaml;
    };

  # `sudo netbird-setup`, once (stacks/netbird/README.md, "Setting up").
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "netbird-setup";
      runtimeInputs = [
        config.virtualisation.docker.package
        pkgs.curl
        pkgs.jq
      ];
      text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile (netbird + "/setup.sh"));
    })
  ];
}
