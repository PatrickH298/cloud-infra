# The relay's VM (hosts/netbird-relay): one without a data disk, stacks or
# backups. machine.nix has what stands in for the outside. Let's Encrypt is not
# there, so the relay gets a certificate made for the test.
#
# - The key the install put on the disk opens its secrets, and the relay
#   starts with the one it shares with NetBird's server.
# - It answers at its public name, over TCP and UDP, and its metrics stay
#   closed. When it does not, an alert says so.
# - The nightly run reboots it for a new kernel, and does nothing else.
{
  name = "netbird-relay";

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      name = "netbird-relay.holderhub.net";
      cert = pkgs.runCommand "test-certificate" { nativeBuildInputs = [ pkgs.openssl ]; } ''
        mkdir $out
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 3650 -nodes \
          -keyout $out/key.pem -out $out/cert.pem -subj /CN=${name} -addext subjectAltName=DNS:${name}
      '';
    in
    {
      imports = [
        ../hosts/netbird-relay
        ./machine.nix
      ];
      test.dataDisk = false;
      test.secrets.netbird-relay-auth-secret = "test-relay";
      # In the test's own secrets file, like the others.
      sops.secrets.netbird-relay-auth-secret.sopsFile = lib.mkForce config.sops.defaultSopsFile;
      networking.hosts."127.0.0.1" = [ name ];
      systemd.services.netbird-relay.environment = {
        NB_LETSENCRYPT_DOMAINS = lib.mkForce null;
        NB_TLS_CERT_FILE = "${cert}/cert.pem";
        NB_TLS_KEY_FILE = "${cert}/key.pem";
        SSL_CERT_FILE = "${cert}/cert.pem";
      };
    };

  testScript = builtins.readFile ./helpers.py + ''
    machine.start(allow_reboot=True)
    machine.wait_for_unit("multi-user.target")
    # As nixos-anywhere leaves it (README.md, "The VM at OVH").
    machine.succeed(
        "install -d -m 0700 /srv/secrets",
        "install -m 0400 /etc/test/age.key /srv/secrets/age.key",
    )
    machine.reboot()

    with subtest("The relay starts, with its secret"):
        machine.wait_for_unit("netbird-relay.service")
        machine.succeed("grep -x NB_AUTH_SECRET=test-relay /run/secrets/rendered/netbird-relay.env")
        assert machine.succeed("stat -c '%U %a' /run/secrets/rendered/netbird-relay.env").strip() == "root 400"
        machine.fail("systemctl cat docker.service")

    with subtest("It answers at its public name, and only its own ports are open"):
        machine.wait_until_succeeds("systemctl start netbird-relay-health.service", timeout=60)
        machine.succeed("ss -Hltn 'sport = :443' | grep -q .", "ss -Hlun 'sport = :443' | grep -q .")
        rules = machine.succeed("iptables -S nixos-fw")
        for port in ["tcp --dport 22 ", "tcp --dport 443 ", "udp --dport 443 "]:
            assert port in rules, f"{port}is not open: {rules}"
        assert "9090" not in rules and "9000" not in rules, rules

    with subtest("Its addresses are configured as OVH wants them"):
        network = machine.succeed("networkctl cat 10-ovh.network")
        for line in ["DHCP=ipv4", "IPv6AcceptRA=false", "Address=2604:2dc0:101:200::1ade/128", "Gateway=2604:2dc0:101:200::1", "GatewayOnLink=true"]:
            assert line in network.splitlines(), f"no '{line}': {network}"

    with subtest("An alert when it does not answer"):
        alerts = pushes()
        machine.succeed("systemctl stop netbird-relay.service")
        machine.fail("systemctl start netbird-relay-health.service")
        machine.wait_until_succeeds(f"test $(grep -c 'POST /pushover .*encrypted=1' /var/log/stand-in.log) -eq {alerts + 1}", timeout=120)
        machine.succeed("systemctl start netbird-relay.service")

    with subtest("The nightly run: nothing without a new kernel, a reboot with one"):
        calendar = machine.succeed("systemctl show -p TimersCalendar --value nightly.timer")
        assert "06:00:00 America/New_York" in calendar, calendar
        boot = machine.succeed("cat /proc/sys/kernel/random/boot_id")
        machine.succeed("systemctl start nightly.service")
        assert machine.succeed("cat /proc/sys/kernel/random/boot_id") == boot
        machine.succeed("ln -sfn /var/empty /run/booted-system")
        machine.execute("systemctl start --no-block nightly.service", check_return=False)
        machine.connected = False
        machine.wait_for_unit("netbird-relay.service")
        assert machine.succeed("cat /proc/sys/kernel/random/boot_id") != boot
  '';
}
