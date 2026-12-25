# ip-valet's own configuration (hosts/ip-valet) in a VM, as it goes through a
# rebuild: a first boot without its data disk, then one with it. machine.nix
# has what stands in for the outside. The VM itself no longer runs the ip-valet
# stack; this test does, because it tests what every VM has, on two stacks of
# which one starts after the other.
#
# - Without the data disk, the VM boots, SSH answers, and nothing starts that
#   would write state to the system disk.
# - With it, the stacks start in order, each container reading its secrets as
#   the user it runs as, and Docker's volumes are the disk's.
# - A switch that brings a new Docker restarts every stack, and keeps Docker's
#   socket.
# - The nightly run stops the stacks, backs /srv up and starts them again. If
#   the backup fails it does the same, says so (encrypted), and keeps its
#   hands off the archives.
# - comin waits meanwhile, and a pause made by hand outlasts the run.
# - A new kernel makes it reboot, and the stacks come back.
{
  name = "ip-valet";

  nodes.machine =
    { lib, ... }:
    {
      imports = [
        ../hosts/ip-valet
        ../hosts/ip-valet/ip-valet.nix
        ./machine.nix
        ./stacks.nix
      ];
      cloud.stacks.ip-valet.src = lib.mkForce ./stacks/ip-valet;
      test.secrets.ipvalet-postgres-password = "test-postgres";
      # As an update of Docker does: its unit changes, and the stacks', which
      # name its package.
      specialisation.docker.configuration = {
        systemd.services.docker.environment.TEST = "changed";
        # Added to what the stacks have (mkForce as in machine.nix).
        cloud.stacks.ingress.env = lib.mkForce "TEST=changed";
        cloud.stacks.ip-valet.env = "TEST=changed";
      };
    };

  testScript = builtins.readFile ./helpers.py + ''
    def monotonic(unit, prop):
        return int(machine.succeed(f"systemctl show -p {prop} --value {unit}"))

    everything = {"ingress/web", "ip-valet/postgres", "ip-valet/api", "ip-valet/sso-web", "ip-valet/outpost"}

    machine.start(allow_reboot=True)

    with subtest("Without the data disk: SSH, and nothing that keeps state"):
        machine.wait_for_unit("multi-user.target")
        machine.succeed("systemctl is-active sshd.service")
        machine.fail("systemctl is-active docker.service")
        machine.fail("systemctl is-active stack-ingress.service")
        machine.fail("systemctl is-active stack-ip-valet.service")
        machine.succeed("test -z \"$(find /srv /var/lib/docker/volumes -type f)\"")

    with subtest("Attach the data disk of a VM that ran before, and reboot"):
        attach_data_disk()
        machine.reboot()

    with subtest("The stacks start, in order"):
        machine.wait_for_unit("stack-ip-valet.service")
        machine.succeed("systemctl is-active stack-ingress.service")
        assert set(containers()) == everything, containers()
        up = monotonic("stack-ingress.service", "ActiveEnterTimestampMonotonic")
        started = monotonic("stack-ip-valet.service", "InactiveExitTimestampMonotonic")
        assert up <= started, f"ip-valet started at {started}, before the ingress was up at {up}"

    with subtest("Secrets: for their user alone, where the compose files expect them"):
        listing = machine.succeed("cd /srv/secrets && find ingress ip-valet -printf '%p %U:%G %m\\n' | sort").split("\n")
        assert [line for line in listing if line] == [
            "ingress 0:0 700",
            "ingress/cf_dns_api_token 65532:65532 400",
            "ip-valet 0:0 711",
            "ip-valet/api 65532:65532 500",
            "ip-valet/api/database-url 65532:65532 400",
            "ip-valet/outpost 1000:1000 500",
            "ip-valet/outpost/token 1000:1000 400",
            "ip-valet/postgres 70:70 500",
            "ip-valet/postgres/password 70:70 400",
            "ip-valet/sso-web 65532:65532 500",
            "ip-valet/sso-web/api-key 65532:65532 400",
            "ip-valet/sso-web/oidc-client-secret 65532:65532 400",
        ], listing
        assert machine.succeed("stat -c '%U %a' /srv/secrets /run/secrets.d").split("\n")[0] == "root 700"

    with subtest("admin: its keys, its uid, sudo without a password"):
        assert machine.succeed("id -u admin").strip() == "1500"
        machine.succeed("grep -q ^ssh- /etc/ssh/authorized_keys.d/admin")
        machine.succeed("su admin -c 'sudo -n true'")
        settings = machine.succeed("sshd -T -C user=admin,host=x,addr=192.0.2.1").lower().splitlines()
        for line in ["passwordauthentication no", "permitrootlogin no", "allowusers admin", "authenticationmethods publickey"]:
            assert line in settings, f"sshd has no '{line}': {settings}"

    with subtest("IPv6 routes are still learned once Docker forwards IPv6"):
        machine.succeed("networkctl cat 10-lightsail.network | grep -x IPv6AcceptRA=true")

    with subtest("The heartbeat pings"):
        machine.succeed("systemctl start heartbeat.service", "grep -q 'GET /heartbeat ' /var/log/stand-in.log")

    with subtest("A switch to a new Docker restarts every stack, and keeps Docker's socket"):
        before = containers()
        docker_up = monotonic("docker.service", "ActiveEnterTimestampMonotonic")
        socket = machine.succeed("stat -c %i /run/docker.sock")
        # It fails if a stack does not reload.
        switch = machine.succeed("/run/current-system/specialisation/docker/bin/switch-to-configuration test 2>&1")
        reloaded = [line for line in switch.splitlines() if line.startswith("reloading the following units")]
        assert "stack-ingress.service" in reloaded[0] and "stack-ip-valet.service" in reloaded[0], switch
        assert monotonic("docker.service", "ActiveEnterTimestampMonotonic") > docker_up, "Docker was not restarted"
        assert machine.succeed("stat -c %i /run/docker.sock") == socket, "Docker's socket was replaced"
        machine.wait_for_unit("stack-ip-valet.service")
        machine.succeed("systemctl is-active stack-ingress.service")
        after = containers()
        assert set(after) == everything, after
        assert all(after[c] != before[c] for c in before), "a container was kept"

    with subtest("The nightly run fails without a repository, and the stacks come back"):
        machine.wait_until_succeeds("comin status")
        before = containers()
        alerts = pushes()
        machine.fail("systemctl start nightly.service")
        after = containers()
        assert set(after) == everything, after
        assert all(after[c] != before[c] for c in before), "a stack was not stopped"
        machine.wait_until_succeeds("grep -q 'POST /pushover ' /var/log/stand-in.log")
        machine.wait_until_fails("systemctl is-active 'notify-failure@*'")
        assert pushes() == alerts + 1, pushes()
        # The run's lines are in the message, encrypted: none of them shows.
        machine.succeed("journalctl -u nightly.service | grep 'Backing up' >/dev/null")
        machine.fail("grep 'POST /pushover ' /var/log/stand-in.log | grep Backing")
        machine.fail("comin status | grep 'suspended: yes'")

    with subtest("With one, it backs up /srv and keeps the newest archives"):
        machine.succeed("borg-run init --encryption repokey-blake2")
        machine.succeed("echo row > /srv/ip-valet/postgres/table")
        for _ in range(3):
            machine.succeed("systemctl start nightly.service")
        assert set(containers()) == everything, containers()
        names = archives()
        assert len(names) == 2 and all(name.startswith("bytebandit-") for name in names), names
        files = machine.succeed(f"borg-run list --short ::{names[-1]}").split("\n")
        for path in ["srv/ip-valet/postgres/table", "srv/docker/volumes/ingress_state/_data/from-before", "srv/secrets/age.key"]:
            assert path in files, f"{path} is not in the archive"

    with subtest("A pause made by hand outlasts the run"):
        machine.succeed("comin suspend", "systemctl start nightly.service")
        machine.succeed("comin status | grep 'suspended: yes'")
        machine.succeed("comin resume")

    with subtest("A unit that keeps failing sends three alerts an hour"):
        alerts = pushes()
        for _ in range(4):
            machine.succeed("systemctl start notify-failure@flapping.service")
        assert pushes() == alerts + 3, pushes() - alerts

    with subtest("A new kernel: the run reboots the VM, and the stacks come back"):
        boot = machine.succeed("cat /proc/sys/kernel/random/boot_id")
        machine.succeed("ln -sfn /var/empty /run/booted-system")
        machine.execute("systemctl start --no-block nightly.service", check_return=False)
        machine.connected = False
        machine.wait_for_unit("stack-ip-valet.service")
        assert machine.succeed("cat /proc/sys/kernel/random/boot_id") != boot
        assert set(containers()) == everything, containers()
        assert len(archives()) == 2
  '';
}
