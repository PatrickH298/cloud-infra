{
  description = "The cloud VMs' systems: NixOS on Lightsail and at OVH, with their compose stacks";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # Partitions the system disk at the install (modules/system-disk.nix).
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Deploys main as it changes (modules/deploy.nix).
    comin = {
      url = "github:nlewo/comin";
      inputs.nixpkgs.follows = "nixpkgs";
      # Only comin's formatter. Without this it brings its own nixpkgs, which
      # an update of flake.lock may name nixpkgs. Renovate would take that one
      # for ours, and not see NixOS's next release.
      inputs.treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
    };
    # admin's login keys (modules/base.nix).
    ssh-pubkeys = {
      url = "github:PatrickH298/ssh-pubkeys";
      flake = false;
    };
  };

  outputs =
    { self, nixpkgs, ... }@inputs:
    let
      system = "x86_64-linux";
      inherit (nixpkgs) lib;
      pkgs = nixpkgs.legacyPackages.${system};
      host =
        module:
        lib.nixosSystem {
          specialArgs = { inherit inputs; };
          modules = [
            module
            { nixpkgs.hostPlatform = system; }
          ];
        };
      vms = {
        authentik = host ./hosts/authentik;
        ip-valet = host ./hosts/ip-valet;
        netbird = host ./hosts/netbird;
        netbird-relay = host ./hosts/netbird-relay;
      };
    in
    {
      # Named as Terraform names the VMs (terraform/main.tf). netbird-relay is
      # the one it does not install.
      nixosConfigurations = vms // {
        # The netbird VM's comin looks for its old name until it has deployed
        # this. To go in the next change.
        headscale = vms.netbird;
      };

      # The version flake.lock's nixpkgs has, for install.sh, and for the install
      # by hand at OVH.
      packages.${system}.nixos-anywhere = pkgs.nixos-anywhere;

      # What CI runs (.github/workflows/nixos.yml).
      checks.${system} =
        # <vm>: the whole system, and the script that partitions its disk.
        lib.mapAttrs (
          name: vm:
          pkgs.linkFarm name {
            inherit (vm.config.system.build) toplevel diskoScript;
          }
        ) vms
        # <vm>-stacks: its stacks' compose files, as the VM runs them, and each
        # stack's own checks, where it has stacks.
        // lib.mapAttrs' (
          name: vm:
          lib.nameValuePair "${name}-stacks" (
            pkgs.runCommand "check-${name}-stacks"
              {
                nativeBuildInputs = [
                  pkgs.docker
                  pkgs.jq
                ];
                inherit (vm.config.system.build) stacks;
              }
              ''
                export HOME=$TMPDIR
                bash ${./ci/check-stacks.sh} "$stacks"
                ${lib.concatMapStrings (stack: ''
                  bash ${./stacks}/${stack}/ci/check-compose.sh
                '') (lib.remove "ingress" (lib.attrNames vm.config.cloud.stacks))}
                touch $out
              ''
          )
        ) (lib.filterAttrs (_: vm: vm.config.cloud.stacks != { }) vms)
        # vm-<vm>: its configuration in a VM, with an empty data disk, and
        # small stand-ins for its stacks.
        // lib.mapAttrs' (
          name: _:
          lib.nameValuePair "vm-${name}" (
            pkgs.testers.runNixOSTest {
              imports = [ (./tests + "/${name}.nix") ];
              node.specialArgs = { inherit inputs; };
            }
          )
        ) vms;

      formatter.${system} = pkgs.nixfmt;
    };
}
