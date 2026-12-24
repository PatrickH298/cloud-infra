# Docker, which the stacks run on (stacks.nix). A VM without stacks has none.
{ config, lib, ... }:
let
  enable = config.cloud.stacks != { };
in
{
  virtualisation.docker = {
    inherit enable;
    daemon.settings = {
      # Containers keep running while the daemon is down (a crash). An update
      # restarts them all, with their stacks (stacks.nix).
      live-restore = true;
      # Logs rotate for containers that do not set their own logging.
      log-driver = "local";
      log-opts = {
        max-size = "10m";
        max-file = "5";
      };
    };
  };

  # An update of Docker restarts it in one go, after the stacks' reloads, and
  # the stacks with it (stacks.nix). By default a switch stops Docker and its
  # socket first and starts them last: every stack would reload with no Docker
  # to talk to and fail, and the containers that bind /var/run/docker.sock
  # would keep the old, dead socket.
  systemd.services.docker = lib.mkIf enable { stopIfChanged = false; };
}
