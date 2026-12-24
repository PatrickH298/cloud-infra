# What runs here: the ingress, then authentik, which joins its network.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.sops) placeholder;
  authentik = ../../stacks/authentik;
in
{
  cloud.stacks.ingress = {
    src = ../../stacks/ingress;
    # The wildcard certificate for holderhub.net and *.holderhub.net through
    # Cloudflare DNS-01, and bans for addresses that keep failing to sign in
    # to authentik.
    env = ''
      COMPOSE_FILE=compose.yaml:overlays/acme-dns-cloudflare.yaml:overlays/crowdsec-authentik.yaml
      ACME_DNS_DOMAIN=holderhub.net
    '';
    # Not in stacks/ingress: a change there restarts every VM's ingress.
    files = {
      "overlays/crowdsec-authentik.yaml" = "${authentik}/ingress/crowdsec-authentik.yaml";
      "crowdsec/authentik/authentik-logs.yaml" = "${authentik}/ingress/crowdsec/authentik-logs.yaml";
      "crowdsec/authentik/authentik-bf.yaml" = "${authentik}/ingress/crowdsec/authentik-bf.yaml";
      # Traefik mounts this directory, and Git keeps no empty one. No site
      # here asks for client certificates.
      "traefik/client-ca/.keep" = pkgs.emptyFile;
    };
    links."secrets/cf_dns_api_token" = "/srv/secrets/ingress/cf_dns_api_token";
    dirs = [ { path = "/srv/secrets/ingress"; } ];
    # Zone / Zone / Read and Zone / DNS / Edit on holderhub.net, for this VM's
    # addresses only.
    secrets."/srv/secrets/ingress/cf_dns_api_token" = {
      uid = 65532;
      content = placeholder.cloudflare-dns-token;
    };
  };

  cloud.stacks.authentik = {
    src = lib.fileset.toSource {
      root = authentik;
      fileset = authentik + "/compose.yml";
    };
    after = [ "ingress" ];
    # An update may have to migrate the database before it is healthy.
    waitTimeout = 900;
    # Read by Compose, as root. Its lines: stacks/authentik/README.md,
    # "Secrets".
    secrets."/srv/secrets/authentik.env" = {
      uid = 0;
      content = placeholder.authentik-env;
    };
  };

  sops.secrets = lib.genAttrs [
    "authentik-env"
    "cloudflare-dns-token"
  ] (_: { });
}
