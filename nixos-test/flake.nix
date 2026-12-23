{
  description = "Test: can nixos-anywhere turn a 2 GB Lightsail VM into NixOS?";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # The login keys: admin's, from current-workstations/.
    ssh-pubkeys = {
      url = "github:PatrickH298/ssh-pubkeys";
      flake = false;
    };
  };

  outputs =
    { nixpkgs, ... }@inputs:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      # The system disk is nvme0n1 on Nitro and xvda on Xen, and Lightsail
      # does not say which one a VM gets: install.sh looks, then picks the
      # configuration named after the disk.
      test =
        disk:
        nixpkgs.lib.nixosSystem {
          specialArgs = { inherit inputs; };
          modules = [
            ./configuration.nix
            { disko.devices.disk.main.device = "/dev/${disk}"; }
          ];
        };
    in
    {
      nixosConfigurations = {
        lightsail-test-nvme0n1 = test "nvme0n1";
        lightsail-test-xvda = test "xvda";
      };

      # The version flake.lock's nixpkgs has.
      packages.${system}.nixos-anywhere = pkgs.nixos-anywhere;

      formatter.${system} = pkgs.nixfmt;
    };
}
