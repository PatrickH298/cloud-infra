# The compose stacks. Each runs as a systemd unit, stack-<name>.service, which
# runs `docker compose up` in the stack's directory as built into the Nix
# store, with <name> as the Compose project.
#
# - Start (boot, the nightly run, or a changed secret): the prepare step
#   below, then `up --force-recreate`, so every container reads its secrets
#   afresh.
# - A switch that changes the stack's files reloads the unit instead: the
#   same `up` without --force-recreate, so Compose recreates only the
#   containers whose configuration changed.
# - A restart of Docker (its update) restarts every stack.
# - Stop: `docker compose stop`. Not `down`: the networks a stack creates stay
#   for the stacks that join them.
#
# A stack's name never changes once deployed: it names the Compose project,
# and with it the stack's volumes and networks.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.cloud.stacks;
  docker = lib.getExe config.virtualisation.docker.package;

  dirType = types.submodule {
    options = {
      path = mkOption { type = types.str; };
      uid = mkOption {
        type = types.ints.unsigned;
        default = 0;
        description = "Its owner and group.";
      };
      mode = mkOption {
        type = types.str;
        default = "0700";
      };
    };
  };

  secretType = types.submodule {
    options = {
      uid = mkOption {
        type = types.ints.unsigned;
        description = "Its owner and group: the user the container runs as.";
      };
      content = mkOption {
        type = types.str;
        description = "With config.sops.placeholder where a secret goes.";
      };
    };
  };

  stackType = types.submodule {
    options = {
      src = mkOption {
        type = types.path;
        description = "The stack's compose files, and the files they mount from beside them.";
      };
      files = mkOption {
        type = types.attrsOf types.path;
        default = { };
        description = "This VM's own files, by their path in the stack's directory.";
      };
      links = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = "Symbolic links in the stack's directory, to files on the VM (its secrets).";
      };
      env = mkOption {
        type = types.lines;
        default = "";
        description = ''
          The stack's .env, after DOCKER_GID (the docker group's gid). It is
          in the Nix store, readable by every user: never a secret.
        '';
      };
      after = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Stacks that must be up first: those whose networks this one joins.";
      };
      waitTimeout = mkOption {
        type = types.ints.positive;
        default = 600;
        description = "Seconds `up --wait` may take for every container to be healthy.";
      };
      dirs = mkOption {
        type = types.listOf dirType;
        default = [ ];
        description = "Directories made before every start, in this order, with this owner and mode.";
      };
      secrets = mkOption {
        type = types.attrsOf secretType;
        default = { };
        description = ''
          Files written before every start, by their path on the VM, mode
          0400. Real files, not links: a container that mounts their directory
          could not follow a link out of it.
        '';
      };
    };
  };

  # The stack's directory: its files, its links, and its .env.
  stackDir =
    name: s:
    pkgs.runCommand "stack-${name}"
      {
        dotenv = "DOCKER_GID=${toString config.users.groups.docker.gid}\n${s.env}";
        passAsFile = [ "dotenv" ];
      }
      ''
        cp -r ${s.src} $out
        chmod -R u+w $out
        ${lib.concatStrings (
          lib.mapAttrsToList (path: file: ''
            install -D -m 0444 ${file} $out/${lib.escapeShellArg path}
          '') s.files
          ++ lib.mapAttrsToList (path: target: ''
            mkdir -p "$(dirname $out/${lib.escapeShellArg path})"
            ln -s ${lib.escapeShellArg target} $out/${lib.escapeShellArg path}
          '') s.links
        )}
        cp "$dotenvPath" $out/.env
      '';

  template = path: "stack${lib.replaceStrings [ "/" ] [ "-" ] path}";

  prepare =
    name: s:
    pkgs.writeShellApplication {
      name = "stack-${name}-prepare";
      runtimeInputs = [ pkgs.coreutils ];
      text = ''
        # make <mode> <uid> <directory>
        make() { install -d -m "$1" -o "$2" -g "$2" "$3"; }
        # put <uid> <file> <where>: through a rename, so no container ever
        # reads half a file.
        put() {
          install -m 0400 -o "$1" -g "$1" "$2" "$3.new"
          mv -f "$3.new" "$3"
        }
        make 0700 0 /srv/secrets
      ''
      + lib.concatMapStrings (d: ''
        make ${d.mode} ${toString d.uid} ${lib.escapeShellArg d.path}
      '') s.dirs
      + lib.concatStrings (
        lib.mapAttrsToList (path: secret: ''
          put ${toString secret.uid} ${
            lib.escapeShellArgs [
              config.sops.templates.${template path}.path
              path
            ]
          }
        '') s.secrets
      );
    };

  compose =
    name: s: args:
    lib.escapeShellArgs (
      [
        docker
        "compose"
        "--project-name"
        name
        "--project-directory"
        (stackDir name s)
      ]
      ++ args
    );

  up = s: [
    "up"
    "--detach"
    "--wait"
    "--wait-timeout"
    (toString s.waitTimeout)
    "--remove-orphans"
  ];
in
{
  options.cloud.stacks = mkOption {
    type = types.attrsOf stackType;
    default = { };
    description = "The compose stacks, by name: the Compose project's name too.";
  };

  config = {
    assertions = lib.concatLists (
      lib.mapAttrsToList (
        name: s:
        map (other: {
          assertion = cfg ? ${other};
          message = "Stack ${name} starts after ${other}, which is not a stack.";
        }) s.after
      ) cfg
    );

    sops.templates = lib.mkMerge (
      lib.mapAttrsToList (
        name: s:
        lib.mapAttrs' (
          path: secret:
          lib.nameValuePair (template path) {
            inherit (secret) content;
            restartUnits = [ "stack-${name}.service" ];
          }
        ) s.secrets
      ) cfg
    );

    systemd.services = lib.mapAttrs' (
      name: s:
      lib.nameValuePair "stack-${name}" {
        description = "Compose stack ${name}";
        wantedBy = [ "multi-user.target" ];
        # An update of Docker restarts every stack, so that no container goes
        # on under the Docker that started it: they stop, Docker restarts,
        # they start, in their order.
        partOf = [ "docker.service" ];
        # Wants, never Requires: a restart of one stack must not restart the
        # stacks after it.
        wants = [
          "docker.service"
          "network-online.target"
        ]
        ++ map (o: "stack-${o}.service") s.after;
        after = [
          "docker.service"
          "network-online.target"
        ]
        ++ map (o: "stack-${o}.service") s.after;
        # Its state and secrets are on the data disk.
        unitConfig.RequiresMountsFor = [ "/srv" ];
        reloadIfChanged = true;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # Compose reads COMPOSE_FILE's paths from the working directory,
          # not the project directory.
          WorkingDirectory = stackDir name s;
          ExecStartPre = lib.getExe (prepare name s);
          ExecStart = compose name s (up s ++ [ "--force-recreate" ]);
          ExecReload = [
            (lib.getExe (prepare name s))
            (compose name s (up s))
          ];
          ExecStop = compose name s [ "stop" ];
          # Pulling a new image comes before the wait.
          TimeoutStartSec = "1h";
          TimeoutStopSec = "5min";
        };
      }
    ) cfg;

    # Every stack's directory, by name, and what each one is given, for
    # ci/check-stacks.sh: what CI checks is what the VM runs.
    system.build.stacks = pkgs.linkFarm "stacks" (
      lib.mapAttrs stackDir cfg
      // {
        "stacks.json" = pkgs.writeText "stacks.json" (
          builtins.toJSON (
            lib.mapAttrs (_: s: {
              inherit (s) after;
              dirs = map (d: d.path) s.dirs;
              secrets = lib.attrNames s.secrets;
            }) cfg
          )
        );
      }
    );
  };
}
