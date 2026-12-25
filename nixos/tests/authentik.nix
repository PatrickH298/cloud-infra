# What the authentik VM (hosts/authentik) has of its own, in a VM with its data
# disk: its secrets as one file of variables, its archives' name and the time
# of its nightly run. ip-valet.nix tests what every VM has. machine.nix has
# what stands in for the outside.
{
  name = "authentik";

  nodes.machine =
    { lib, ... }:
    {
      imports = [
        ../hosts/authentik
        ./machine.nix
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
