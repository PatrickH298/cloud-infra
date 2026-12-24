# The secrets: secrets/<vm>.yaml, encrypted with sops, which the VM decrypts
# at every boot and switch into /run/secrets, in memory (sops-nix).
#
# This repository is public, so anyone can keep a copy of the encrypted file.
# The VM's key is therefore a post-quantum age key made for this purpose, not
# one derived from its SSH host key. It lives on the data disk, so a rebuilt
# VM reads its secrets without anyone's help.
{ inputs, ... }:
{
  imports = [ inputs.sops-nix.nixosModules.sops ];

  sops = {
    age = {
      keyFile = "/srv/secrets/age.key";
      sshKeyPaths = [ ];
    };
    gnupg.sshKeyPaths = [ ];
    # As a unit, which waits for the data disk. The default, an activation
    # script, runs before it is mounted.
    useSystemdActivation = true;
  };
}
