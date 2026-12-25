# Headscale: the coordination server of a private network of Tailscale
# clients. It tells the devices of each other and hands out their addresses;
# their traffic goes from device to device, encrypted between them, or
# through a relay (DERP) where no direct way is found.
#
# - It answers on 443 itself, with a Let's Encrypt certificate it gets and
#   renews through port 80. No Traefik: nothing else runs here, and Tailscale
#   clients switch protocols on their connection, which a proxy can break.
# - People sign in through authentik. When Headscale starts while authentik is
#   down, it runs without it until its next start: devices already in the
#   network stay connected, and new ones join by command (docs/headscale.md).
# - Who reaches what is secrets/headscale-policy.hujson: groups of people, and
#   what each group may reach. It is encrypted, because this repository is
#   public. A change is applied without disconnecting anyone.
# - Its state is /srv/headscale, on the data disk: the database, its keys and
#   its certificate. Without the keys, every device would have to join again.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  name = "headscale.holderhub.net";
  state = "/srv/headscale";

  # Before a reload. Headscale would only log that a policy is broken, and keep
  # the last one until it next starts, which it then refuses to do. And a
  # deployment does not wait for the reload, so this says it itself.
  checkPolicy = pkgs.writeShellApplication {
    name = "headscale-check-policy";
    runtimeInputs = [
      config.services.headscale.package
      config.cloud.alerts.sender
    ];
    text = ''
      if ! out=$(headscale policy check --file ${config.sops.secrets.headscale-policy.path} 2>&1); then
        echo "$out" >&2
        printf 'The last one stays in force until Headscale restarts, at the latest in the nightly run. Then it will not start.\n%s\n' "$out" |
          cloud-alert --priority 1 --title "headscale: the new policy is broken" -
        exit 1
      fi
    '';
  };
in
{
  services.headscale = {
    enable = true;
    # IPv4 and IPv6.
    address = "[::]";
    port = 443;
    settings = {
      server_url = "https://${name}";
      tls_letsencrypt_hostname = name;
      tls_letsencrypt_challenge_type = "HTTP-01";
      tls_letsencrypt_listen = ":80";
      tls_letsencrypt_cache_dir = lib.mkForce "${state}/acme";

      # Its remote control, which `headscale` on the VM does not use. By
      # default it is on every address.
      grpc_listen_addr = "127.0.0.1:50443";

      noise.private_key_path = "${state}/noise_private.key";
      database.sqlite.path = "${state}/db.sqlite";

      derp = {
        # A relay of our own, for this network's devices alone. Tailscale's
        # public relays stay in the list (the module's default): each device
        # uses the nearest, and one is there while this VM is down. Headscale
        # does not start without that list, which it fetches from Tailscale:
        # should that fail, it tries again every 5 seconds.
        server = {
          enabled = true;
          region_id = 999;
          region_code = "holderhub";
          region_name = "holderhub.net";
          verify_clients = true;
          stun_listen_addr = "[::]:3478";
          private_key_path = "${state}/derp_server_private.key";
        };
      };

      dns = {
        # <device>.tailnet.holderhub.net, inside the network only: there is no
        # such name in Cloudflare.
        magic_dns = true;
        base_domain = "tailnet.holderhub.net";
        # Devices keep their own DNS servers for everything else.
        override_local_dns = false;
      };

      policy.path = config.sops.secrets.headscale-policy.path;

      oidc = {
        issuer = "https://auth.holderhub.net/application/o/headscale/";
        client_id = "headscale";
        client_secret_path = config.sops.secrets.headscale-oidc-client-secret.path;
        # An outage of authentik must not take the network down with it.
        only_start_if_oidc_is_available = false;
        # Only members of this authentik group, its child groups' included.
        # Without it, everyone with an account there could join. authentik's
        # "profile" names only the groups a person is in directly; "groups" is
        # a mapping of our own there, which adds their parents
        # (docs/headscale.md, "authentik").
        allowed_groups = [ "Headscale" ];
        scope = [
          "openid"
          "profile"
          "email"
          "groups"
        ];
        # authentik calls no address verified by default. Nothing here goes
        # by the address: a person is their authentik id.
        email_verified_required = false;
        pkce.enabled = true;
      };
    };
  };

  sops.secrets.headscale-oidc-client-secret = {
    owner = "headscale";
    restartUnits = [ "headscale.service" ];
  };

  sops.secrets.headscale-policy = {
    sopsFile = ../../secrets/headscale-policy.hujson;
    format = "binary";
    owner = "headscale";
    reloadUnits = [ "headscale.service" ];
  };

  # Fixed, because the files on the data disk outlive the system: a rebuilt VM
  # could give the user another uid.
  users.users.headscale.uid = 1501;
  users.groups.headscale.gid = 1501;

  systemd.services.headscale = {
    unitConfig.RequiresMountsFor = [ "/srv" ];
    serviceConfig = {
      # "+": as root, which /srv belongs to.
      ExecStartPre = "+${lib.getExe' pkgs.coreutils "install"} -d -m 0700 -o headscale -g headscale ${state}";
      ReadWritePaths = [ "-${state}" ];
      # Reads the policy again.
      ExecReload = [
        "+${lib.getExe checkPolicy}"
        "${lib.getExe' pkgs.coreutils "kill"} -HUP $MAINPID"
      ];
    };
  };

  cloud.alerts.onFailure = [ "headscale" ];
  # Stopped for the backup, so that the database is copied whole.
  cloud.nightly.units = [ "headscale.service" ];

  networking.firewall = {
    allowedTCPPorts = [
      80
      443
    ];
    # STUN, with which devices behind a router learn their public address.
    # Terraform opens it in Lightsail's firewall too (terraform/main.tf).
    allowedUDPPorts = [ 3478 ];
  };
}
