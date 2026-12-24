{
  description = "The cloud VMs' systems: NixOS on Lightsail, with their compose stacks";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # Partitions the system disk at the install (modules/lightsail.nix).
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
      pkgs = nixpkgs.legacyPackages.${system};
      host =
        module:
        nixpkgs.lib.nixosSystem {
          specialArgs = { inherit inputs; };
          modules = [
            module
            { nixpkgs.hostPlatform = system; }
          ];
        };
    in
    {
      # Named as Terraform names the VMs (terraform/main.tf).
      nixosConfigurations.ip-valet = host ./hosts/ip-valet;

      # The version flake.lock's nixpkgs has, for install.sh.
      packages.${system}.nixos-anywhere = pkgs.nixos-anywhere;

      # CI builds each one as its own job (.github/workflows/nixos.yml).
      checks.${system} = {
        # The whole system, and the script that partitions its disk.
        ip-valet = pkgs.linkFarm "ip-valet" {
          inherit (self.nixosConfigurations.ip-valet.config.system.build) toplevel diskoScript;
        };
        # ip-valet's own configuration in a VM, with small stand-in stacks and
        # an empty data disk: the first boots, the secrets, the nightly run
        # and the alerts.
        vm = pkgs.testers.runNixOSTest {
          imports = [ ./tests/vm.nix ];
          node.specialArgs = { inherit inputs; };
        };
        # Every stack's compose files, as the VM runs them.
        compose =
          pkgs.runCommand "check-compose"
            {
              nativeBuildInputs = [
                pkgs.docker
                pkgs.jq
              ];
              inherit (self.nixosConfigurations.ip-valet.config.system.build) stacks;
            }
            ''
              export HOME=$TMPDIR
              bash ${./ci/check-stacks.sh} "$stacks"
              cp -r ${./stacks/ip-valet} ip-valet
              bash ip-valet/ci/check-compose.sh
              touch $out
            '';
      };

      formatter.${system} = pkgs.nixfmt;
    };
}
