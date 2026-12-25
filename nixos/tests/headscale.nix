# What the headscale VM (hosts/headscale) has of its own, in a VM with its data
# disk: NetBird's secrets and state, its archives' name and the time of its
# nightly run. And what a VM without containers so far needs to start with them.
# ip-valet.nix tests what every VM has. machine.nix has what stands in for the
# outside, and stacks/netbird/ci/smoke-test.sh runs the real NetBird.
{
  name = "headscale";

  nodes.machine =
    { config, lib, ... }:
    {
      imports = [
        ../hosts/headscale
        ./machine.nix
        ./stacks.nix
      ];
      cloud.stacks.netbird.src = lib.mkForce ./stacks/netbird;
      # The stand-in ingress wants the secret that this VM's has no use for.
      cloud.stacks.ingress = {
        links."secrets/cf_dns_api_token" = "/srv/secrets/ingress/cf_dns_api_token";
        dirs = [ { path = "/srv/secrets/ingress"; } ];
        secrets."/srv/secrets/ingress/cf_dns_api_token" = {
          uid = 65532;
          content = "test";
        };
      };
      # In the test's own secrets file, like the others.
      sops.secrets =
        lib.genAttrs [ "netbird-relay-secret" "netbird-session-key" "netbird-store-key" ]
          (_: {
            sopsFile = lib.mkForce config.sops.defaultSopsFile;
          });
      test.secrets.netbird-relay-secret = "test-relay";
    };

  testScript = builtins.readFile ./helpers.py + ''
    everything = {"ingress/web", "netbird/server"}

    machine.start(allow_reboot=True)
    machine.wait_for_unit("multi-user.target")
    attach_data_disk()
    # Headscale kept its state on it, and Docker nothing.
    machine.succeed(
        "mount /dev/vdb /mnt",
        "rm -r /mnt/docker",
        "install -d -m 0700 -o 1501 /mnt/headscale",
        "touch /mnt/headscale/db.sqlite",
        "umount /mnt",
    )
    machine.reboot()

    with subtest("Docker starts on a data disk that has no volumes yet"):
        machine.wait_for_unit("docker.service")
        machine.succeed("findmnt /var/lib/docker/volumes")
        # What the stand-in for the ingress wants before it is healthy.
        machine.wait_until_succeeds("touch /srv/docker/volumes/ingress_state/_data/from-before", timeout=120)

    with subtest("The stacks start, NetBird with its secrets and its state"):
        machine.wait_for_unit("stack-netbird.service")
        assert set(containers()) == everything, containers()
        listing = machine.succeed("cd /srv && stat -c '%n %u:%g %a' secrets/netbird.env netbird netbird/healthy").splitlines()
        assert listing[:2] == ["secrets/netbird.env 0:0 400", "netbird 1502:1502 700"], listing
        machine.succeed("command -v netbird-setup")
        assert machine.succeed("hostname").strip() == "netbird"

    with subtest("The nightly run, after ip-valet's"):
        calendar = machine.succeed("systemctl show -p TimersCalendar --value nightly.timer")
        assert "05:30:00 America/New_York" in calendar, calendar
        machine.succeed("borg-run init --encryption repokey-blake2")
        before = containers()
        machine.succeed("systemctl start nightly.service")
        after = containers()
        assert set(after) == everything, after
        assert all(after[c] != before[c] for c in before), "a stack was not stopped"
        names = archives()
        assert len(names) == 1 and names[0].startswith("netbird-"), names
        files = machine.succeed(f"borg-run list --short ::{names[0]}").splitlines()
        for path in ["srv/netbird/healthy", "srv/secrets/netbird.env", "srv/secrets/age.key", "srv/headscale/db.sqlite"]:
            assert path in files, f"{path} is not in the archive"
  '';
}
