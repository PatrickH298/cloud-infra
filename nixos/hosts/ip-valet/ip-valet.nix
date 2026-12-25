# The ip-valet stack, off since January 2, 2027: this VM no longer imports this
# file. To turn ip-valet back on, add it to default.nix's imports: its data is
# still on the data disk. tests/ip-valet.nix uses it.
{ config, lib, ... }:
let
  inherit (config.sops) placeholder;
  secrets = "/srv/secrets/ip-valet";
in
{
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
    "ipvalet-postgres-password"
    "ipvalet-sso-web-api-key"
    "ipvalet-sso-web-oidc-client-secret"
    "ipvalet-outpost-token"
  ] (_: { });
}
