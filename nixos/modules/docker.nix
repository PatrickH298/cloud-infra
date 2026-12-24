# Docker, which the stacks run on (stacks.nix).
{
  virtualisation.docker = {
    enable = true;
    daemon.settings = {
      # Containers keep running while the daemon restarts (an update).
      live-restore = true;
      # Logs rotate for containers that do not set their own logging.
      log-driver = "local";
      log-opts = {
        max-size = "10m";
        max-file = "5";
      };
    };
    # Images no container uses, once a week. Never volumes.
    autoPrune = {
      enable = true;
      flags = [ "--all" ];
    };
  };
}
