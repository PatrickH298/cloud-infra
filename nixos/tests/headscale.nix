# The headscale VM (hosts/headscale) with two Tailscale clients, which run on
# the VM itself, as ordinary processes. machine.nix has what stands in for the
# outside. Let's Encrypt is not there, so Headscale gets a certificate made for
# the test.
#
# - Without the data disk nothing starts that would write state.
# - Headscale starts while authentik is down, and devices join by command.
# - With authentik there, a new device's link leads to its sign-in page.
# - The devices reach each other, as far as the policy lets them. A new policy
#   applies at a reload, and a broken one sends an alert and changes nothing.
# - The devices find the services' names. A new list applies at a reload, and a
#   broken one sends an alert and changes nothing.
# - The nightly run stops Headscale, backs up its state and starts it again,
#   and the devices are still in the network.
{
  name = "headscale";

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # Like the real one: everyone who signed in reaches the shared server,
      # and admins every device.
      policy = admins: ''
        {
          // A comment, which plain JSON does not allow.
          "groups": { "group:admins": ["patrick@", "not-here-yet@"${admins}] },
          "tagOwners": { "tag:shared": ["group:admins"] },
          "grants": [
            { "src": ["autogroup:member"], "dst": ["autogroup:self"], "ip": ["*"] },
            { "src": ["autogroup:member"], "dst": ["tag:shared"], "ip": ["tcp:8080"] },
            { "src": ["group:admins"], "dst": ["*"], "ip": ["*"] },
          ],
        }
      '';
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

      # In the test's own secrets file, like the others.
      sops.secrets = lib.genAttrs [ "headscale-policy" "headscale-services" ] (_: {
        sopsFile = lib.mkForce config.sops.defaultSopsFile;
        format = lib.mkForce "yaml";
      });
      test.secrets = {
        headscale-policy = policy "";
        headscale-services = builtins.toJSON {
          addresses = [
            "100.64.9.9"
            "fd7a:115c:a1e0::99"
          ];
          names = [ "tv" ];
        };
      };

      networking.hosts."127.0.0.1" = [ name ];
      security.pki.certificateFiles = [ "${cert}/cert.pem" ];
      services.headscale.settings = {
        tls_letsencrypt_hostname = lib.mkForce "";
        tls_cert_path = "${cert}/cert.pem";
        tls_key_path = "${cert}/key.pem";
        # In place of Tailscale's public relays, without which devices do not
        # find each other. The real VM relays nothing.
        derp = {
          urls = lib.mkForce [ ];
          server = {
            enabled = lib.mkForce true;
            region_id = 999;
            region_code = "test";
            region_name = "test";
            verify_clients = true;
            stun_listen_addr = "[::]:3478";
          };
        };
        oidc.issuer = lib.mkForce "http://127.0.0.1:8081/application/o/headscale/";
      };

      environment.systemPackages = [ pkgs.tailscale ];
      environment.etc."test/alice-is-admin".text = policy '', "alice@"'';
      systemd.services = {
        authentik.serviceConfig.ExecStart = "${lib.getExe pkgs.python3} -m http.server 8081 --bind 127.0.0.1 --directory ${authentik}";
      }
      // lib.genAttrs [ "laptop" "phone" "server" "visitor" ] (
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


    def gets_through(device, other):
        """Whether a request from one device reaches the web server beside the other."""
        path = f"/from-{device}-{machine.succeed('cat /proc/sys/kernel/random/uuid').strip()}"
        request = f"printf 'GET {path} HTTP/1.0\\r\\n\\r\\n' | timeout 15 " + tailscale(device, f"nc {other} 8080")
        machine.execute(request)
        return machine.execute(f"grep -F 'GET {path} ' /var/log/stand-in.log")[0] == 0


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
        machine.succeed("cd /srv/headscale && test -s db.sqlite -a -s noise_private.key")

    with subtest("Devices join by command, and reach each other"):
        for name, device in [("patrick", "laptop"), ("alice", "phone")]:
            machine.succeed(f"headscale users create {name}")
            users = json.loads(machine.succeed("headscale users list --output json"))
            user = next(u["id"] for u in users if u["name"] == name)
            key = machine.succeed(f"headscale preauthkeys create --user {user}").split()[-1]
            machine.succeed(join(device) + f" --auth-key={key} --timeout=60s")
        key = machine.succeed("headscale preauthkeys create --tags tag:shared").split()[-1]
        machine.succeed(join("server") + f" --auth-key={key} --timeout=60s")
        reach()
        status = json.loads(machine.succeed(tailscale("laptop", "status --json")))
        assert status["Self"]["DNSName"] == "laptop.tailnet.holderhub.net.", status["Self"]
        assert status["Self"]["Relay"] == "test", status["Self"]

    with subtest("The policy: in no group, alice reaches the shared server, and not an admin's device"):
        assert gets_through("phone", "server")
        assert gets_through("laptop", "server")
        assert not gets_through("server", "phone")
        assert gets_through("laptop", "phone")
        assert not gets_through("phone", "laptop")

    with subtest("A broken policy sends an alert and changes nothing"):
        policy = "$(readlink -f /run/secrets/headscale-policy)"
        machine.succeed(f"cp {policy} /tmp/policy", f"echo '{{' > {policy}")
        alerts = pushes()
        machine.fail("systemctl reload headscale.service")
        assert pushes() == alerts + 1, pushes()
        machine.succeed("systemctl is-active headscale.service")
        assert gets_through("laptop", "phone")
        assert not gets_through("phone", "laptop")

    with subtest("A new policy applies at a reload, without a restart"):
        pid = machine.succeed("systemctl show -p MainPID --value headscale.service")
        machine.succeed(f"cat /etc/test/alice-is-admin > {policy}", "systemctl reload headscale.service")
        retry(lambda _: gets_through("phone", "laptop"), timeout_seconds=60)
        assert machine.succeed("systemctl show -p MainPID --value headscale.service") == pid
        machine.succeed(f"cat /tmp/policy > {policy}", "systemctl reload headscale.service")
        retry(lambda _: not gets_through("phone", "laptop"), timeout_seconds=60)

    with subtest("Devices find the services' names, and a broken list changes nothing"):
        def finds(name, kind, address):
            return machine.execute(tailscale("phone", f"dns query {name}.holderhub.net {kind}") + f" | grep -F ' {address}'")[0] == 0

        services = "$(readlink -f /run/secrets/headscale-services)"
        retry(lambda _: finds("tv", "A", "100.64.9.9") and finds("tv", "AAAA", "fd7a:115c:a1e0::99"), timeout_seconds=60)
        assert not finds("read", "A", "100.64.9.9")
        machine.succeed(f"cp {services} /tmp/services")
        machine.succeed(f"""echo '{{"addresses": ["100.64.9.9"], "names": ["tv", "read"]}}' > {services}""", "systemctl reload headscale.service")
        retry(lambda _: finds("read", "A", "100.64.9.9"), timeout_seconds=60)
        alerts = pushes()
        machine.succeed(f"echo '{{' > {services}", "systemctl reload headscale.service")
        assert pushes() == alerts + 1, pushes()
        assert finds("read", "A", "100.64.9.9")
        # Nor does it keep Headscale from starting.
        machine.succeed("systemctl restart headscale.service")
        machine.wait_for_open_port(443)
        machine.succeed(f"cat /tmp/services > {services}", "systemctl reload headscale.service")
        retry(lambda _: finds("tv", "A", "100.64.9.9"), timeout_seconds=60)

    with subtest("With authentik there, a new device's link leads to its sign-in"):
        machine.succeed("systemctl start authentik.service")
        machine.wait_for_open_port(8081)
        machine.succeed("systemctl restart headscale.service")
        machine.wait_for_open_port(443)
        machine.execute(join("visitor") + " --timeout=20s >/tmp/visitor 2>&1")
        link = machine.succeed("grep -o 'https://headscale.holderhub.net/[^ ]*' /tmp/visitor").strip()
        page = machine.succeed(f"curl -sS -i '{link}'")
        for part in ["http://127.0.0.1:8081/authorize?", "client_id=VHgWm9TwNKIlB8pIq4OXLLZjwWm4dMbvXBhgygPo", "code_challenge_method=S256", "headscale.holderhub.net%2Foidc%2Fcallback"]:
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
        retry(lambda _: pushes() == alerts + 1, timeout_seconds=60)
        machine.wait_for_open_port(443)
  '';
}
