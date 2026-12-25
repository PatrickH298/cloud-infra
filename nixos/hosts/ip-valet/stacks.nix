# What runs here: the ingress, alone since ip-valet was shut down
# (ip-valet.nix). It keeps ip-valet's networks, and answers 404 on its names.
{ config, ... }:
{
  cloud.stacks.ingress = {
    src = ../../stacks/ingress;
    # The wildcard certificate for holderhub.net and *.holderhub.net through
    # Cloudflare DNS-01, and compose.override.yaml last: the networks Traefik
    # shares with ip-valet's services. ip-valet's API only accepts client
    # certificates from ip-valet's CA.
    env = ''
      COMPOSE_FILE=compose.yaml:overlays/acme-dns-cloudflare.yaml:compose.override.yaml
      ACME_DNS_DOMAIN=holderhub.net
      MTLS_CLIENT_CAS=ipvalet
    '';
    files = {
      "compose.override.yaml" = ../../stacks/ip-valet/ingress/compose.override.yaml;
      # A certificate, so public. Its key is not on the VM.
      "traefik/client-ca/ipvalet.pem" = ./client-ca.pem;
    };
    links."secrets/cf_dns_api_token" = "/srv/secrets/ingress/cf_dns_api_token";
    dirs = [ { path = "/srv/secrets/ingress"; } ];
    # Zone / Zone / Read and Zone / DNS / Edit on holderhub.net, for this VM's
    # addresses only.
    secrets."/srv/secrets/ingress/cf_dns_api_token" = {
      uid = 65532;
      content = config.sops.placeholder.cloudflare-dns-token;
    };
  };

  sops.secrets.cloudflare-dns-token = { };
}
