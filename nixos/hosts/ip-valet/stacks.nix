# What runs here: the ingress, then ip-valet, which joins its networks.
{ config, lib, ... }:
let
  inherit (config.sops) placeholder;
  secrets = "/srv/secrets/ip-valet";
in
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
      content = placeholder.cloudflare-dns-token;
    };
  };

  # One directory of secrets per service, owned by the user it runs as.
  # sso-web's rules are not here: they are on the data disk, in
  # /srv/ip-valet/config/sso-web/rules.conf.
  cloud.stacks.ip-valet = {
    src = lib.fileset.toSource {
      root = ../../stacks/ip-valet;
      fileset = ../../stacks/ip-valet/compose.yml;
    };
    after = [ "ingress" ];
    dirs = [
      {
        path = secrets;
        mode = "0711";
      }
      {
        path = "${secrets}/postgres";
        uid = 70;
        mode = "0500";
      }
      {
        path = "${secrets}/api";
        uid = 65532;
        mode = "0500";
      }
      {
        path = "${secrets}/sso-web";
        uid = 65532;
        mode = "0500";
      }
      {
        path = "${secrets}/outpost";
        uid = 1000;
        mode = "0500";
      }
    ];
    secrets = {
      # Must keep matching the database, which has its own copy.
      "${secrets}/postgres/password" = {
        uid = 70;
        content = "${placeholder.ipvalet-postgres-password}\n";
      };
      "${secrets}/api/database-url" = {
        uid = 65532;
        content = "postgres://ipvalet:${placeholder.ipvalet-postgres-password}@postgres:5432/ipvalet?sslmode=disable\n";
      };
      "${secrets}/sso-web/api-key" = {
        uid = 65532;
        content = "${placeholder.ipvalet-sso-web-api-key}\n";
      };
      "${secrets}/sso-web/oidc-client-secret" = {
        uid = 65532;
        content = "${placeholder.ipvalet-sso-web-oidc-client-secret}\n";
      };
      "${secrets}/outpost/token" = {
        uid = 1000;
        content = "${placeholder.ipvalet-outpost-token}\n";
      };
    };
  };

  sops.secrets = lib.genAttrs [
    "cloudflare-dns-token"
    "ipvalet-postgres-password"
    "ipvalet-sso-web-api-key"
    "ipvalet-sso-web-oidc-client-secret"
    "ipvalet-outpost-token"
  ] (_: { });
}
