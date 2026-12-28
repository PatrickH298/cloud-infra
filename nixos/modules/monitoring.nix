# The VM's logs and metrics, sent to Nexus at home, which keeps them and shows
# them in Grafana.
#
#   the journal, containers included    --systemd-journal-upload--> vlagent --> Nexus
#   node-exporter, cAdvisor, comin, ... ---------------------------> vmagent --> Nexus
#
# - Over NetBird (netbird.nix), with a password that can add and not read.
# - Nothing here needs Nexus: while it does not answer, both agents keep what
#   they have on disk, up to a limit, and send it later. vlagent is between
#   because the journal's own upload has nothing to wait in.
# - Everything listens on the VM alone.
# - Where Nexus takes them in is a secret like the password: this repository is
#   public.
{
  config,
  lib,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.cloud.monitoring;
  exporters = config.services.prometheus.exporters;
  docker = config.virtualisation.docker.enable;
  host = config.networking.hostName;
  inherit (config.sops) placeholder secrets templates;

  ports = {
    vlagent = 9429;
    vmagent = 8429;
    cadvisor = 8098;
  };
  local = port: "127.0.0.1:${toString port}";

  job = name: target: {
    job_name = name;
    static_configs = [ { targets = [ target ]; } ];
  };

  # Should memory run out, these go before a database does.
  expendable.serviceConfig.OOMScoreAdjust = 500;

  # An agent that sends to Nexus: where to, and Nexus's name in a hosts file
  # of its own, because no DNS server the VM asks knows it.
  sender = lib.recursiveUpdate expendable {
    requires = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
    # Go's own resolver, which reads that file. The system's would ask nscd,
    # which reads the VM's.
    environment.GODEBUG = "netdns=go";
    serviceConfig = {
      EnvironmentFile = templates."ingest.env".path;
      BindReadOnlyPaths = [ "${templates."ingest-hosts".path}:/etc/hosts" ];
    };
  };
  restartUnits = [
    "vlagent.service"
    "vmagent.service"
  ];
in
{
  options.cloud.monitoring = {
    enable = lib.mkEnableOption "sending logs and metrics to Nexus";
    scrape = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Other places to read metrics from, at /metrics: <name> = <host>:<port>.";
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets =
      lib.genAttrs
        [
          # https://<name>
          "ingest-url"
          # Its line in a hosts file: <Nexus's address in NetBird> <name>
          "ingest-hosts"
          # This VM's own. Its user is the VM's name.
          "ingest-password"
        ]
        (_: {
          sopsFile = ../secrets + "/${host}-monitoring.yaml";
          inherit restartUnits;
        });
    sops.templates = {
      "ingest.env" = {
        content = "INGEST_URL=${placeholder.ingest-url}\n";
        inherit restartUnits;
      };
      "ingest-hosts" = {
        content = ''
          127.0.0.1 localhost
          ${placeholder.ingest-hosts}
        '';
        # The agents run as users of their own.
        mode = "0444";
        inherit restartUnits;
      };
    };

    # --- logs ----------------------------------------------------------------

    services.journald.upload = {
      enable = true;
      settings.Upload.URL = "http://${local ports.vlagent}/insert/journald";
    };
    services.vlagent = {
      enable = true;
      remoteWrite = {
        # systemd fills it in.
        url = "\${INGEST_URL}/insert/native";
        basicAuthUsername = host;
        basicAuthPasswordFile = secrets.ingest-password.path;
        maxDiskUsagePerUrl = "1GB";
      };
      extraArgs = [
        "-httpListenAddr=${local ports.vlagent}"
        "-memory.allowedBytes=64MB"
        # As on Nexus: what tells one source from another, and what is left out.
        "-journald.streamFields=_HOSTNAME,_SYSTEMD_UNIT,CONTAINER_NAME"
        "-journald.ignoreFields=CONTAINER_ID_FULL,CONTAINER_TAG,_CAP_EFFECTIVE,_MACHINE_ID,_STREAM_ID,_SYSTEMD_INVOCATION_ID"
      ];
    };

    # --- metrics -------------------------------------------------------------

    services.prometheus.exporters.node = {
      enable = true;
      listenAddress = "127.0.0.1";
      # The units' states, the stacks' included.
      enabledCollectors = [ "systemd" ];
      extraFlags = [
        "--collector.systemd.enable-restarts-metrics"
        "--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|run|nix/store|var/lib/docker/.+)($|/)"
        "--collector.netdev.device-exclude=^(veth.*|lo)$"
      ];
    };

    # What each container and each of the system's own services uses.
    services.cadvisor = {
      enable = true;
      port = ports.cadvisor;
      extraOptions = [
        "-docker_only=true"
        "-raw_cgroup_prefix_whitelist=/system.slice"
        "-housekeeping_interval=30s"
        # Compose's labels alone, not every one an image has.
        "-store_container_labels=false"
        "-whitelisted_container_labels=com.docker.compose.project,com.docker.compose.service"
        "-enable_metrics=cpu,memory,network,diskIO,oom_event"
      ]
      # Docker's own containerd, which keeps the images: without it, cAdvisor
      # finds no container.
      ++ lib.optional docker "-containerd=/run/docker/containerd/containerd.sock";
    };

    services.vmagent = {
      enable = true;
      remoteWrite = {
        url = "\${INGEST_URL}/api/v1/write";
        basicAuthUsername = host;
        basicAuthPasswordFile = secrets.ingest-password.path;
      };
      extraArgs = [
        "-httpListenAddr=${local ports.vmagent}"
        "-memory.allowedBytes=64MB"
        "-remoteWrite.maxDiskUsagePerURL=1GB"
      ];
      # The password's file is not there when this is built.
      checkConfig = false;
      prometheusConfig = {
        global = {
          scrape_interval = "30s";
          external_labels.host = host;
        };
        scrape_configs = [
          (job "node" (local exporters.node.port))
          (
            job "cadvisor" (local ports.cadvisor)
            // {
              # Of the units, services alone, under their own name: not every
              # mount and scope.
              metric_relabel_configs = [
                {
                  source_labels = [ "id" ];
                  regex = "/system\\.slice/(?:.+/)?([^/]+)\\.service";
                  target_label = "unit";
                }
                {
                  source_labels = [
                    "id"
                    "name"
                    "unit"
                  ];
                  regex = "/system\\.slice.*;;";
                  action = "drop";
                }
              ];
            }
          )
          (job "comin" (local config.services.comin.exporter.port))
          (job "vlagent" (local ports.vlagent))
          (job "vmagent" (local ports.vmagent))
        ]
        ++ lib.mapAttrsToList job cfg.scrape;
      };
    };

    systemd.services = {
      systemd-journal-upload = {
        wants = [ "vlagent.service" ];
        after = [ "vlagent.service" ];
      };
      vlagent = sender;
      vmagent = sender;
      cadvisor = lib.mkMerge [
        expendable
        (lib.mkIf docker {
          partOf = [ "docker.service" ];
          # It asks Docker at its start, whose socket would start Docker.
          # Without the data disk Docker cannot, and the boot would wait for
          # the two of them again and again.
          unitConfig.RequiresMountsFor = [ "/srv" ];
        })
      ];
      prometheus-node-exporter = expendable;
    };

    cloud.alerts.onFailure = [
      "vlagent"
      "vmagent"
    ];
  };
}
