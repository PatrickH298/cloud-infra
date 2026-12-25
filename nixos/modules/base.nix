# The admin login, SSH and Nix's own settings.
{
  inputs,
  lib,
  modulesPath,
  pkgs,
  ...
}:
let
  # Every *.pub file in ssh-pubkeys' current-workstations. flake.lock pins
  # ssh-pubkeys, so a new key arrives with a flake.lock update.
  keys = "${inputs.ssh-pubkeys}/current-workstations";
in
{
  imports = [ "${modulesPath}/profiles/minimal.nix" ];

  # The nightly run and the archives' names follow it.
  time.timeZone = "America/New_York";

  # Accounts come from this configuration alone: no passwd, no useradd.
  users.mutableUsers = false;

  # The one login. uid 1500, so no container's uid maps to an account with
  # sudo (authentik's containers run as 1000). No password: SSH keys only.
  # Lightsail has no console to type one into, and OVH's is for its boot menu.
  users.groups.admin.gid = 1500;
  users.users.admin = {
    isNormalUser = true;
    uid = 1500;
    group = "admin";
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keyFiles = map (name: "${keys}/${name}") (
      lib.filter (lib.hasSuffix ".pub") (lib.attrNames (builtins.readDir keys))
    );
  };
  security.sudo.wheelNeedsPassword = false;
  security.sudo.execWheelOnly = true;

  # Open to the internet, keys only.
  services.openssh = {
    enable = true;
    # Only the keys above: nothing on the VM can add one for admin.
    authorizedKeysInHomedir = false;
    settings = {
      AllowUsers = [ "admin" ];
      AuthenticationMethods = "publickey";
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      X11Forwarding = false;
      MaxAuthTries = 3;
      LoginGraceTime = 30;
    };
  };

  environment.systemPackages = [
    pkgs.curl
    pkgs.jq
    pkgs.rsync
    pkgs.tmux
  ];

  nix = {
    channel.enable = false;
    settings = {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      auto-optimise-store = true;
      # Only admin (through sudo) and root talk to the Nix daemon.
      allowed-users = [ "@wheel" ];
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 14d";
    };
    # A deployment builds beside the running stacks, on two cores.
    daemonCPUSchedPolicy = "idle";
    daemonIOSchedClass = "idle";
  };
}
