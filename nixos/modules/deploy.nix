# Deployments: comin (https://github.com/nlewo/comin) watches main of this
# repository and, within a minute of a change, builds the VM's system with
# flake.lock and switches to it. CI has built it before the merge.
#
# - The repository is public, so the VM needs no key to read it. Whoever can
#   push to main has root on the VM: main is protected.
# - Only main: comin's testing branch is off, so nothing deploys that no one
#   merged.
# - A failed build sends comin's error once per commit (comin retries it
#   every 30 seconds), a failed switch every time.
# - The nightly run pauses comin (nightly.nix), and reboots for a new kernel.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  host = config.networking.hostName;

  # comin says what it did in COMIN_* variables.
  tell = what: ''
    subject=''${COMIN_GIT_MSG:-}
    printf 'Commit %s: %s\n%s\n' "''${sha:0:12}" "''${subject%%$'\n'*}" "''${COMIN_ERROR_MSG:-}" |
      ${lib.getExe config.cloud.alerts.sender} --priority 1 --title "${host}: ${what} failed" -
  '';
  hook =
    name: text:
    lib.getExe (
      pkgs.writeShellApplication {
        name = "comin-${name}-hook";
        runtimeInputs = [ pkgs.coreutils ];
        text = ''
          [ "''${COMIN_STATUS:-}" = failed ] || exit 0
          sha=''${COMIN_GIT_SHA:-unknown}
          ${text}
        '';
      }
    );
in
{
  imports = [ inputs.comin.nixosModules.comin ];

  services.comin = {
    enable = true;
    # Built from this flake's nixpkgs (flake.nix: comin follows it).
    package = inputs.comin.packages.${pkgs.stdenv.hostPlatform.system}.comin;
    repositorySubdir = "nixos";
    remotes = [
      {
        name = "origin";
        url = "https://github.com/PatrickH298/cloud-infra.git";
        branches.main.name = "main";
        # An empty name turns the testing branch off.
        branches.testing.name = "";
      }
    ];
    # Its metrics on this host alone, and its controls (suspend, switch) for
    # admin.
    exporter.listen_address = "127.0.0.1";
    grpc.unix_socket_group = "wheel";
    postBuildCommand = hook "build" ''
      seen=/run/comin-build-failed/$sha
      [ ! -e "$seen" ] || exit 0
      mkdir -p /run/comin-build-failed
      touch "$seen"
      ${tell "a build"}
    '';
    postDeploymentCommand = hook "deployment" (tell "a deployment");
  };

  # An evaluation takes about 1 GB. Should memory run out all the same, it is
  # what goes, not a database.
  systemd.services.comin.serviceConfig = {
    Nice = 10;
    OOMScoreAdjust = 500;
  };
}
