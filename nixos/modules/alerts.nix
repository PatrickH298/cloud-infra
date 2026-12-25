# How a VM says that something needs a person: Pushover, end-to-end encrypted
# (scripts/pushover_e2ee.py), and a healthchecks.io heartbeat.
#
# - A unit in cloud.alerts.onFailure that fails sends its last journal lines,
#   at most three times an hour each: comin and Docker restart themselves
#   every few seconds while they keep failing.
# - The heartbeat pings its check every five minutes, so a VM that is down or
#   offline, or came up without its data disk (and so without its secrets),
#   raises an alert there.
# - cloud-alert sends one from another module (deploy.nix) or by hand.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.cloud.alerts;
  host = config.networking.hostName;

  sender =
    let
      script = pkgs.writers.writePython3Bin "pushover-e2ee" {
        libraries = [ pkgs.python3Packages.cryptography ];
        flakeIgnore = [ "E501" ];
      } (builtins.readFile ../scripts/pushover_e2ee.py);
    in
    pkgs.writeShellApplication {
      name = "cloud-alert";
      text = ''
        export PUSHOVER_API_URL=${lib.escapeShellArg cfg.pushoverApi}
        exec ${lib.getExe script} --config ${config.sops.templates."pushover.json".path} "$@"
      '';
    };
in
{
  options.cloud.alerts = {
    pushoverApi = mkOption {
      type = types.str;
      default = "https://api.pushover.net/1/messages.json";
      description = "Pushover's API, or the VM test's stand-in for it.";
    };
    sender = mkOption {
      type = types.package;
      readOnly = true;
      default = sender;
      description = "cloud-alert --title TITLE [--priority N] MESSAGE (or - for standard input).";
    };
    onFailure = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Services (without .service) whose failure sends their last journal lines.";
    };
  };

  config = {
    sops.secrets = lib.genAttrs [
      "pushover-token"
      "pushover-user"
      "pushover-e2ee-key"
      "heartbeat-url"
    ] (_: { });
    sops.templates."pushover.json".content = builtins.toJSON {
      pushover = {
        token = config.sops.placeholder.pushover-token;
        user = config.sops.placeholder.pushover-user;
        e2ee_key = config.sops.placeholder.pushover-e2ee-key;
      };
    };

    cloud.alerts.onFailure = [
      "comin"
      "nightly"
    ]
    ++ lib.optional config.virtualisation.docker.enable "docker"
    ++ map (s: "stack-${s}") (lib.attrNames config.cloud.stacks);

    environment.systemPackages = [ sender ];

    systemd.services = {
      "notify-failure@" = {
        description = "Send a Pushover about the failure of %i";
        path = [
          sender
          pkgs.gawk
        ];
        serviceConfig.Type = "oneshot";
        scriptArgs = "%i";
        # The count is kept in /run: systemd's own start limit forgets it
        # whenever it unloads the finished instance, which it does at once.
        script = ''
          unit=$1
          sent=/run/notify-failure/$unit
          mkdir -p /run/notify-failure
          touch "$sent"
          now=$(date +%s)
          awk -v since=$((now - 3600)) '$1 > since' "$sent" >"$sent.recent"
          mv "$sent.recent" "$sent"
          if [ "$(wc -l <"$sent")" -ge 3 ]; then
            echo "Three alerts for $unit in the last hour already: not sending this one"
            exit 0
          fi
          echo "$now" >>"$sent"

          # The lines of its last run.
          id=$(systemctl show -p InvocationID --value "$unit")
          journalctl "_SYSTEMD_INVOCATION_ID=$id" -n 15 -o cat --no-pager |
            cloud-alert --priority 1 --title "${host}: $unit failed" -
        '';
      };

      heartbeat = {
        description = "Ping the healthchecks.io heartbeat";
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        path = [ pkgs.curl ];
        serviceConfig = {
          Type = "oneshot";
          # The URL reaches the unprivileged service as a credential, and
          # curl on its standard input, never on a command line.
          DynamicUser = true;
          LoadCredential = "url:${config.sops.secrets.heartbeat-url.path}";
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
        };
        script = ''
          curl -fsS -m 10 --retry 3 --retry-delay 5 -o /dev/null -K - <<<"url = \"$(<"$CREDENTIALS_DIRECTORY/url")\""
        '';
      };
    }
    // lib.genAttrs cfg.onFailure (_: {
      onFailure = [ "notify-failure@%n.service" ];
    });

    systemd.timers.heartbeat = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "5min";
        AccuracySec = "10s";
      };
    };
  };
}
