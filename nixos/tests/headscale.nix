# The headscale VM (hosts/headscale) with two Tailscale clients, which run on
# the VM itself, as ordinary processes. machine.nix has what stands in for the
# outside. Let's Encrypt is not there, so Headscale gets a certificate made for
# the test.
#
# - Without the data disk nothing starts that would write state.
# - Headscale starts while authentik is down, and devices join by command.
# - With authentik there, a new device's link leads to its sign-in page.
# - The devices reach each other, through the VM's own relay.
# - The nightly run stops Headscale, backs up its state and starts it again,
#   and the devices are still in the network.
{
  name = "headscale";

  nodes.machine =
    { lib, pkgs, ... }:
    let
      name = "headscale.holderhub.net";
      cert = pkgs.runCommand "test-certificate" { nativeBuildInputs = [ pkgs.openssl ]; } ''
        mkdir $out
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 3650 -nodes \
          -keyout $out/key.pem -out $out/cert.pem -subj /CN=${name} -addext subjectAltName=DNS:${name}
      '';
      # What Headscale asks authentik for when it starts.
      authentik = pkgs.writeTextDir "application/o/headscale/.well-known/openid-configuration" (
        builtins.toJSON {
          issuer = "http://127.0.0.1:8081/application/o/headscale/";
          authorization_endpoint = "http://127.0.0.1:8081/authorize";
          token_endpoint = "http://127.0.0.1:8081/token";
          jwks_uri = "http://127.0.0.1:8081/jwks";
        }
      );
      client = {
        after = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
        scriptArgs = "%i";
      };
    in
    {
      imports = [
        ../hosts/headscale
        ./machine.nix
      ];

      networking.hosts."127.0.0.1" = [ name ];
      security.pki.certificateFiles = [ "${cert}/cert.pem" ];
      services.headscale.settings = {
        tls_letsencrypt_hostname = lib.mkForce "";
        tls_cert_path = "${cert}/cert.pem";
        tls_key_path = "${cert}/key.pem";
        derp.urls = lib.mkForce [ ];
        oidc.issuer = lib.mkForce "http://127.0.0.1:8081/application/o/headscale/";
      };

      environment.systemPackages = [ pkgs.tailscale ];
      systemd.services = {
        authentik.serviceConfig.ExecStart = "${lib.getExe pkgs.python3} -m http.server 8081 --bind 127.0.0.1 --directory ${authentik}";
      }
      // lib.genAttrs [ "laptop" "phone" "visitor" ] (
        device:
        client
        // {
          serviceConfig = {
            StateDirectory = device;
            RuntimeDirectory = device;
          };
          script = ''
            exec ${lib.getExe' pkgs.tailscale "tailscaled"} --tun=userspace-networking --port=0 \
              --statedir=/var/lib/${device} --socket=/run/${device}/tailscaled.sock
          '';
        }
      );
    };

  testScript = builtins.readFile ./helpers.py + ''
    import json


    def tailscale(device, command):
        return f"tailscale --socket=/run/{device}/tailscaled.sock {command}"


    def join(device):
        return tailscale(device, f"up --login-server=https://headscale.holderhub.net --hostname={device}")


    def reach():
        """Each device reaches the other, by name."""
        machine.wait_until_succeeds(tailscale("laptop", "ping --c 3 --until-direct=false phone"), timeout=120)
        machine.wait_until_succeeds(tailscale("phone", "ping --c 3 --until-direct=false laptop"), timeout=120)


    machine.start(allow_reboot=True)

    with subtest("Without the data disk: SSH, and no Headscale"):
        machine.wait_for_unit("multi-user.target")
        machine.succeed("systemctl is-active sshd.service")
        machine.fail("systemctl is-active headscale.service")
        machine.succeed("test -z \"$(find /srv -type f)\"")
        machine.fail("command -v docker")

    attach_data_disk()
    machine.reboot()

    with subtest("Headscale starts without authentik, with its state on the data disk"):
        machine.wait_for_unit("headscale.service")
        machine.wait_for_open_port(443)
        machine.succeed("curl -fsS https://headscale.holderhub.net/health")
        machine.succeed("journalctl -u headscale | grep 'falling back to CLI based authentication'")
        assert machine.succeed("stat -c '%U %u %a' /srv/headscale").split() == ["headscale", "1501", "700"]
        machine.succeed("cd /srv/headscale && test -s db.sqlite -a -s noise_private.key -a -s derp_server_private.key")

    with subtest("Devices join by command, and reach each other"):
        machine.succeed("headscale users create patrick")
        user = json.loads(machine.succeed("headscale users list --output json"))[0]["id"]
        for device in ["laptop", "phone"]:
            key = machine.succeed(f"headscale preauthkeys create --user {user}").split()[-1]
            machine.succeed(join(device) + f" --auth-key={key} --timeout=60s")
        reach()
        status = json.loads(machine.succeed(tailscale("laptop", "status --json")))
        assert status["Self"]["DNSName"] == "laptop.tailnet.holderhub.net.", status["Self"]
        assert status["Self"]["Relay"] == "holderhub", status["Self"]

    with subtest("With authentik there, a new device's link leads to its sign-in"):
        machine.succeed("systemctl start authentik.service")
        machine.wait_for_open_port(8081)
        machine.succeed("systemctl restart headscale.service")
        machine.wait_for_open_port(443)
        machine.execute(join("visitor") + " --timeout=20s >/tmp/visitor 2>&1")
        link = machine.succeed("grep -o 'https://headscale.holderhub.net/[^ ]*' /tmp/visitor").strip()
        page = machine.succeed(f"curl -sS -i '{link}'")
        for part in ["http://127.0.0.1:8081/authorize?", "client_id=headscale", "code_challenge_method=S256", "headscale.holderhub.net%2Foidc%2Fcallback"]:
            assert part in page, page

    with subtest("The nightly run backs Headscale up, and the devices stay"):
        calendar = machine.succeed("systemctl show -p TimersCalendar --value nightly.timer")
        assert "05:30:00 America/New_York" in calendar, calendar
        machine.succeed("borg-run init --encryption repokey-blake2")
        before = machine.succeed("systemctl show -p MainPID --value headscale.service")
        machine.succeed("systemctl start nightly.service")
        machine.wait_for_open_port(443)
        assert machine.succeed("systemctl show -p MainPID --value headscale.service") != before
        names = archives()
        assert len(names) == 1 and names[0].startswith("headscale-"), names
        files = machine.succeed(f"borg-run list --short ::{names[0]}").splitlines()
        for path in ["srv/headscale/db.sqlite", "srv/headscale/noise_private.key", "srv/secrets/age.key"]:
            assert path in files, f"{path} is not in the archive"
        # Closed cleanly: nothing left outside the database file.
        assert "srv/headscale/db.sqlite-wal" not in files, files
        reach()

    with subtest("A failure sends an alert"):
        alerts = pushes()
        machine.succeed("systemctl kill -s KILL headscale.service")
        machine.wait_until_succeeds("grep -c 'POST /pushover ' /var/log/stand-in.log")
        machine.wait_until_fails("systemctl is-active 'notify-failure@*'")
        assert pushes() == alerts + 1, pushes()
        machine.wait_for_open_port(443)
  '';
}
