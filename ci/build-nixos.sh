#!/bin/bash
# Before an apply that installs NixOS on a VM (terraform/nixos.tf): builds that
# VM's system here first. A system that does not build then stops the apply
# while the old VM still runs, and the VM is not down while it builds. A plan
# that installs nothing needs none of this, and gets none.
#
# Run from terraform/ after `terraform plan -out=tfplan`.
set -euo pipefail

mapfile -t vms < <(terraform show -json "${1:-tfplan}" |
  jq -r '.resource_changes[]? | select(.type == "terraform_data" and .name == "nixos_install" and any(.change.actions[]; . == "create")) | .index')
if ((${#vms[@]} == 0)); then
  echo "The plan installs no VM."
  exit 0
fi

../ci/install-nix.sh
PATH=$PATH:/nix/var/nix/profiles/default/bin
cd ../nixos
for vm in "${vms[@]}"; do
  echo "=== $vm"
  nix build --no-update-lock-file --no-link ".#nixos-anywhere" \
    ".#nixosConfigurations.$vm.config.system.build.toplevel" \
    ".#nixosConfigurations.$vm.config.system.build.diskoScript"
done
