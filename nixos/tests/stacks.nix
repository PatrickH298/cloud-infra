# What stands in for the stacks in a VM's test (ip-valet.nix, authentik.nix):
# small ones under the real ones' names, and the one image they run.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  image = pkgs.dockerTools.buildImage {
    name = "stack-test";
    tag = "latest";
    copyToRoot = [ pkgs.busybox ];
  };
in
{
  cloud.stacks.ingress = {
    src = lib.mkForce ./stacks/ingress;
    files = lib.mkForce { };
    env = lib.mkForce "";
  };
  # There is no registry to pull from.
  # Wants, not Requires, so that a restart of Docker reaches the stacks
  # through their own units alone (../modules/stacks.nix). And nothing
  # without the data disk, as the stacks, or `docker load` would have the
  # socket start Docker again and again.
  systemd.services.load-test-image = {
    wants = [ "docker.service" ];
    after = [ "docker.service" ];
    unitConfig.RequiresMountsFor = [ "/srv" ];
    wantedBy = [ "stack-ingress.service" ];
    before = [ "stack-ingress.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = "${lib.getExe config.virtualisation.docker.package} load -i ${image}";
  };
}
