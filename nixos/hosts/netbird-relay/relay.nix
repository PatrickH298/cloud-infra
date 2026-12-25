# NetBird's relay, at rels://netbird-relay.holderhub.net:443. Where two devices
# find no direct way to each other, it passes their traffic on, still encrypted
# between the two: it sees who talks to whom, and how much.
#
# - On port 443, which networks that block most others let through: WebSocket
#   over TCP, and QUIC over UDP. So nothing stands in front of it, and it gets
#   its own certificate from Let's Encrypt, over the same port.
# - It is nixpkgs' version, which flake.lock's daily update moves, and may be
#   older than NetBird's server (stacks/netbird): the server's version comes
#   with its own pull request. 0.82.0 was tried with server and devices of
#   0.85.1, over both protocols.
# - It takes the devices the server sent, whom it knows by a secret the two
#   share (secrets/netbird-relay-auth.yaml).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  name = "netbird-relay.holderhub.net";
  health = "127.0.0.1:9000";
in
{
  # A file of its own, because the server's VM reads it too.
  sops.secrets.netbird-relay-auth-secret.sopsFile = ../../secrets/netbird-relay-auth.yaml;
  sops.templates."netbird-relay.env" = {
    content = ''
      NB_AUTH_SECRET=${config.sops.placeholder.netbird-relay-auth-secret}
    '';
    restartUnits = [ "netbird-relay.service" ];
  };

  systemd.services.netbird-relay = {
    description = "NetBird's relay";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    # Its secret comes from sops-install-secrets.
    requires = [ "sops-install-secrets.service" ];
    after = [
      "network-online.target"
      "sops-install-secrets.service"
    ];
    environment = {
      NB_LISTEN_ADDRESS = ":443";
      NB_EXPOSED_ADDRESS = "rels://${name}:443";
      NB_LETSENCRYPT_DOMAINS = name;
      NB_LETSENCRYPT_DATA_DIR = "/var/lib/netbird-relay";
      NB_HEALTH_LISTEN_ADDRESS = health;
    };
    serviceConfig = {
      ExecStart = lib.getExe' pkgs.netbird-relay "netbird-relay";
      EnvironmentFile = config.sops.templates."netbird-relay.env".path;
      Restart = "always";
      RestartSec = 5;
      DynamicUser = true;
      # The certificate, and the account it was asked for with.
      StateDirectory = "netbird-relay";
      StateDirectoryMode = "0700";
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectProc = "invisible";
      ProtectSystem = "strict";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
      ];
    };
  };

  # The relay's own check calls it at its public name, and so notices a
  # certificate that ran out, too. The heartbeat (modules/alerts.nix) says
  # only that the VM is up.
  systemd.services.netbird-relay-health = {
    description = "Check that NetBird's relay answers at its public name";
    after = [ "netbird-relay.service" ];
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      # The first call for a new certificate may take longer than the check
      # allows.
      ExecStart = "${lib.getExe pkgs.curl} -sS --fail-with-body --max-time 10 --retry 4 --retry-delay 15 --retry-all-errors http://${health}/health";
    };
  };
  systemd.timers.netbird-relay-health = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "15min";
    };
  };

  cloud.alerts.onFailure = [
    "netbird-relay"
    "netbird-relay-health"
  ];

  # Its metrics are on port 9090 of every address, and stay closed.
  networking.firewall = {
    allowedTCPPorts = [ 443 ];
    allowedUDPPorts = [ 443 ];
  };

  # What QUIC asks for: with the kernel's own limits it drops packets when it
  # is busy.
  boot.kernel.sysctl = {
    "net.core.rmem_max" = 7500000;
    "net.core.wmem_max" = 7500000;
  };
}
