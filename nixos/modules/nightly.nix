# The nightly run: Borg takes /srv with the stacks (and what else writes there)
# stopped, then the VM reboots if a deployment left it a new kernel.
# scripts/nightly.sh says how, but for its last step, the reboot, which is
# scripts/reboot-for-kernel.sh: a VM with nothing worth keeping (repo = null)
# has no Borg, and its nightly run is that step alone.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.cloud.nightly;
  backup = cfg.repo != null;

  borgRun = pkgs.writeShellApplication {
    name = "borg-run";
    runtimeInputs = [
      pkgs.borgbackup
      pkgs.openssh
    ];
    # borg with the VM's repository settings: `sudo borg-run list`, say. The
    # passphrase and the SSH key stay in /run/secrets: Borg reads the one
    # through BORG_PASSCOMMAND, ssh the other with -i.
    text = ''
      export BORG_REPO=${lib.escapeShellArg cfg.repo}
      export BORG_PASSCOMMAND=${lib.escapeShellArg "cat ${config.sops.secrets.borg-passphrase.path}"}
      export BORG_BASE_DIR=/var/lib/borg
      export BORG_RELOCATED_REPO_ACCESS_IS_OK=no
      export BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=no
      export BORG_RSH=${
        lib.escapeShellArg (
          lib.concatStringsSep " " [
            "ssh -i ${config.sops.templates.borg-ssh-key.path}"
            "-o UserKnownHostsFile=${pkgs.writeText "borg-known-hosts" "${cfg.knownHost}\n"}"
            "-o StrictHostKeyChecking=yes -o BatchMode=yes -o ServerAliveInterval=30"
          ]
        )
      }
      install -d -m 0700 "$BORG_BASE_DIR"
      exec borg "$@"
    '';
  };

  nightly = pkgs.writeShellApplication {
    name = "nightly";
    runtimeInputs =
      lib.optional backup borgRun
      ++ [ pkgs.coreutils ]
      ++ lib.optional backup config.services.comin.package
      ++ [ config.systemd.package ]
      ++ lib.optional config.virtualisation.docker.enable config.virtualisation.docker.package;
    text =
      lib.optionalString backup (
        ''
          ${lib.toShellVars {
            units = map (s: "stack-${s}.service") (lib.attrNames config.cloud.stacks) ++ cfg.units;
            prefix = config.networking.hostName;
            keep_last = cfg.keepLast;
          }}
        ''
        + builtins.readFile ../scripts/nightly.sh
      )
      + builtins.readFile ../scripts/reboot-for-kernel.sh;
  };
in
{
  options.cloud.nightly = {
    startAt = mkOption {
      type = types.str;
      default = "05:00 America/New_York";
      description = "When it runs, as systemd's OnCalendar takes it. What runs on the VM is down meanwhile.";
    };
    units = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Units beside the stacks that keep state on /srv: stopped during the backup.";
    };
    repo = mkOption {
      type = types.nullOr types.str;
      description = ''
        The VM's Borg repository. It must exist: nothing here creates one.
        null for no backup.
      '';
    };
    knownHost = mkOption {
      type = types.str;
      description = "The repository server's SSH host key, as a known_hosts line.";
    };
    keepLast = mkOption {
      type = types.ints.positive;
      default = 30;
      description = "Archives kept.";
    };
  };

  config = {
    sops = lib.mkIf backup {
      secrets.borg-passphrase = { };
      secrets.borg-ssh-key = { };
      # ssh refuses a key without its final line break, which the secret may
      # have lost.
      templates.borg-ssh-key.content = ''
        ${config.sops.placeholder.borg-ssh-key}
      '';
    };

    environment.systemPackages = lib.optional backup borgRun;

    systemd.services.nightly = {
      description =
        if backup then
          "Nightly backup, and a reboot for a new kernel"
        else
          "Nightly reboot, if there is a new kernel";
      inherit (cfg) startAt;
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = lib.optional backup "/srv";
      # A deployment must not stop it half-way.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe nightly;
        # The first backup after a rebuild reads everything again.
        TimeoutStartSec = "infinity";
      };
    };
  };
}
