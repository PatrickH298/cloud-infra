# Headscale: the coordination server of a private network of Tailscale
# clients. It tells the devices of each other and hands out their addresses;
# their traffic goes from device to device, encrypted between them, or
# through one of Tailscale's public relays (DERP) where no direct way is found,
# never through this VM.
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
# - The services at home keep their names: secrets/headscale-services.json has
#   Nexus's addresses in this network and the names to answer with them. It is
#   encrypted for the same reason.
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

  records = "/run/headscale/extra-records.json";

  # Writes the services' names as Headscale takes them, which watches the file.
  # With a mistake in the list, the last names stay, or at a start none:
  # Headscale would not start with a broken file.
  writeRecords = pkgs.writeShellApplication {
    name = "headscale-write-records";
    runtimeInputs = [
      pkgs.jq
      config.cloud.alerts.sender
    ];
    # The $names are jq's.
    excludeShellChecks = [ "SC2016" ];
    text = ''
      if out=$(jq -e '
        . as {$addresses, $names}
        | if ($addresses | length) == 0 or ($names | length) == 0 then error("no addresses, or no names") else . end
        | if all($names[]; test("^[a-z0-9-]+$")) then . else error("a name with more than a-z, 0-9 and -") end
        | [$names[] as $name | $addresses[] as $address
           | {name: ($name + ".holderhub.net"), type: (if $address | contains(":") then "AAAA" else "A" end), value: $address}]
      ' ${config.sops.secrets.headscale-services.path} 2>&1); then
        echo "$out" > ${records}
      else
        echo "$out" >&2
        [ -s ${records} ] || echo '[]' > ${records}
        printf 'The last names stay in force until Headscale restarts, at the latest in the nightly run. Then there are none.\n%s\n' "$out" |
          cloud-alert --priority 1 --title "headscale: the list of services is broken" - || true
      fi
      chmod 0644 ${records}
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

      # No relay on this VM: what a relay passes on counts against the VM's
      # traffic allowance. Where two devices find no direct way, Tailscale's
      # public relays pass their traffic on, still encrypted between the two.
      # Headscale fetches the list of them from Tailscale (the module's
      # default) and does not start without it: should that fail, it tries
      # again every 5 seconds.
      derp.server.enabled = false;

      dns = {
        # <device>.tailnet.holderhub.net, inside the network only: there is no
        # such name in Cloudflare.
        magic_dns = true;
        base_domain = "tailnet.holderhub.net";
        # Devices keep their own DNS servers for everything else.
        override_local_dns = false;
        extra_records_path = records;
      };

      policy.path = config.sops.secrets.headscale-policy.path;

      oidc = {
        issuer = "https://auth.holderhub.net/application/o/headscale/";
        # The one authentik generated. Not a secret: every sign-in link holds it.
        client_id = "VHgWm9TwNKIlB8pIq4OXLLZjwWm4dMbvXBhgygPo";
        client_secret_path = config.sops.secrets.headscale-oidc-client-secret.path;
        # An outage of authentik must not take the network down with it.
        only_start_if_oidc_is_available = false;
        # Only members of this authentik group, its child groups' included.
        # Without it, everyone with an account there could join. The names
        # come from the provider's "profile" mapping, which has to add the
        # parents of a person's groups (docs/headscale.md, "authentik").
        allowed_groups = [ "Headscale" ];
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

  sops.secrets.headscale-services = {
    sopsFile = ../../secrets/headscale-services.json;
    format = "binary";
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
      ExecStartPre = [
        "+${lib.getExe' pkgs.coreutils "install"} -d -m 0700 -o headscale -g headscale ${state}"
        "+${lib.getExe writeRecords}"
      ];
      ReadWritePaths = [ "-${state}" ];
      # Reads the services' names and the policy again.
      ExecReload = [
        "+${lib.getExe writeRecords}"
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
  };
}
