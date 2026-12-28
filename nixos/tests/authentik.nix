# What the authentik VM (hosts/authentik) has of its own, in a VM with its data
# disk: its secrets as one file of variables, its archives' name and the time
# of its nightly run. And that its logs and metrics arrive (nexus.nix stands in
# for Nexus). ip-valet.nix tests what every VM has. machine.nix has what stands
# in for the outside.
{
  name = "authentik";

  nodes.machine =
    { lib, ... }:
    {
      imports = [
        ../hosts/authentik
        ./machine.nix
        ./nexus.nix
        ./stacks.nix
      ];
      cloud.stacks.authentik.src = lib.mkForce ./stacks/authentik;
      test.secrets.authentik-env = ''
        POSTGRES_PASSWORD=test-postgres
        AUTHENTIK_SECRET_KEY=test-key=
      '';
    };

  testScript = builtins.readFile ./helpers.py + ''
    everything = {"ingress/web", "authentik/server"}

    machine.start(allow_reboot=True)
    machine.wait_for_unit("multi-user.target")
    attach_data_disk()
    machine.reboot()

    with subtest("The stacks start, authentik with its secrets"):
        machine.wait_for_unit("stack-authentik.service")
        assert set(containers()) == everything, containers()
        listing = machine.succeed("cd /srv/secrets && stat -c '%n %u:%g %a' authentik.env ingress/cf_dns_api_token").splitlines()
        assert listing == ["authentik.env 0:0 400", "ingress/cf_dns_api_token 65532:65532 400"], listing

    with subtest("The logs and metrics arrive, the containers' too"):
        def logs(query):
            machine.wait_until_succeeds(
                f"curl -fsS http://127.0.0.1:9428/select/logsql/query --data-urlencode 'query={query}' | grep .",
                timeout=180,
            )

        def metric(query):
            machine.wait_until_succeeds(
                f"curl -fsS http://127.0.0.1:8428/api/v1/query --data-urlencode 'query={query}' | jq -e '.data.result | length > 0'",
                timeout=180,
            )

        machine.succeed(
            "logger -t test a line from the VM",
            "docker run --rm --name talker stack-test:latest /bin/echo a line from a container",
        )
        logs('_HOSTNAME:authentik SYSLOG_IDENTIFIER:test "a line from the VM"')
        logs('_HOSTNAME:authentik CONTAINER_NAME:talker "a line from a container"')
        for job in ["node", "cadvisor", "comin", "vlagent", "vmagent"]:
            metric(f'up{{job="{job}",host="authentik"}} == 1')
        metric('container_memory_working_set_bytes{name="authentik-server-1"} > 0')
        metric('container_memory_working_set_bytes{unit="docker"} > 0')

    with subtest("Nothing new is open, and nothing gets in over NetBird"):
        rules = machine.succeed("iptables -S nixos-fw")
        assert "51820" not in rules, rules
        for command in ["iptables", "ip6tables"]:
            machine.succeed(
                f"{command} -t mangle -S PREROUTING | grep -x -- '-A PREROUTING -i wt0 -j cloud-netbird'",
                f"{command} -t mangle -S cloud-netbird | tail -1 | grep -x -- '-A cloud-netbird -j DROP'",
            )
        listening = machine.succeed("ss -Hltn")
        for port in [8098, 8429, 9100, 9429]:
            assert f"127.0.0.1:{port} " in listening, listening
            assert f"*:{port} " not in listening and f"0.0.0.0:{port} " not in listening, listening

    with subtest("The nightly run, before ip-valet's"):
        calendar = machine.succeed("systemctl show -p TimersCalendar --value nightly.timer")
        assert "04:30:00 America/New_York" in calendar, calendar
        machine.succeed("borg-run init --encryption repokey-blake2", "echo row > /srv/authentik/postgres/table")
        before = containers()
        machine.succeed("systemctl start nightly.service")
        after = containers()
        assert set(after) == everything, after
        assert all(after[c] != before[c] for c in before), "a stack was not stopped"
        names = archives()
        assert len(names) == 1 and names[0].startswith("authentik-"), names
        files = machine.succeed(f"borg-run list --short ::{names[0]}").splitlines()
        for path in ["srv/authentik/postgres/table", "srv/secrets/authentik.env", "srv/secrets/age.key"]:
            assert path in files, f"{path} is not in the archive"
  '';
}
