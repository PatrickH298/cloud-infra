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
      # Containers log to the VM's journal, for monitoring.nix. `docker logs`
      # still works, and CrowdSec reads them that way too. The labels become
      # the journal's fields COM_DOCKER_COMPOSE_PROJECT and
      # COM_DOCKER_COMPOSE_SERVICE. The stacks' compose files say the same.
      log-driver = "journald";
      log-opts = {
        tag = "{{.Name}}";
        labels = "com.docker.compose.project,com.docker.compose.service";
      };
    };
  };

  # An update of Docker restarts it in one go, after the stacks' reloads, and
  # the stacks with it (stacks.nix). By default a switch stops Docker and its
  # socket first and starts them last: every stack would reload with no Docker
  # to talk to and fail, and the containers that bind /var/run/docker.sock
  # would keep the old, dead socket.
  systemd.services.docker = lib.mkIf enable {
    stopIfChanged = false;
    # The journal counts every container's lines as Docker's. Its default limit
    # would drop lines when someone floods a site with requests, and CrowdSec
    # would not see them.
    serviceConfig = {
      LogRateLimitIntervalSec = "30s";
      LogRateLimitBurst = 100000;
    };
  };

  services.journald.settings.Journal.SystemMaxUse = lib.mkIf enable "2G";
}
