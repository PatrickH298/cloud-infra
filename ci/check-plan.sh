#!/bin/bash
# Checks that a plan which rebuilds a VM also creates, for the new instance,
# what was attached to the old one: the data disk's attachment, the static
# IP's attachment and the firewall. Lightsail drops all three with the old
# instance, but Terraform would keep them in its state and never attach them
# to the new one: the VM would come up without /srv, without its static IPv4
# address and with Lightsail's default firewall, until a later apply
# noticed. replace_triggered_by in lightsail.tf ties them to the instance.
#
# Each must be replaced, or created when it is already gone from the state
# (an apply that stopped half-way detached it).
#
# A VM that runs NixOS (terraform/nixos.tf) must also be installed again, and
# started once its disk is attached: the new instance is stock Debian.
#
# Run from terraform/ after `terraform plan -out=tfplan`. It prints resource
# addresses only, never values.
set -euo pipefail

plan=$(terraform show -json "${1:-tfplan}")

# The VMs (for_each keys) whose instance the plan replaces. Not the NixOS test
# VM (nixos-test.tf), which has no disk or static address.
mapfile -t rebuilt < <(jq -r '.resource_changes[]? | select(.type == "aws_lightsail_instance" and .name == "vm" and (.change.actions | sort) == ["create", "delete"]) | .index' <<<"$plan")

if [ "${#rebuilt[@]}" -eq 0 ]; then
  echo "The plan rebuilds no VM."
  exit 0
fi

failed=0
for vm in "${rebuilt[@]}"; do
  resources=(aws_lightsail_disk_attachment.data aws_lightsail_static_ip_attachment.vm aws_lightsail_instance_public_ports.vm)
  if jq -e --arg vm "$vm" '.planned_values.root_module.resources[]? | select(.type == "terraform_data" and .name == "nixos_install" and .index == $vm)' <<<"$plan" >/dev/null; then
    resources+=(terraform_data.nixos_install terraform_data.nixos_start)
  fi
  for resource in "${resources[@]}"; do
    address="${resource}[\"${vm}\"]"
    if jq -e --arg address "$address" '.resource_changes[]? | select(.address == $address and any(.change.actions[]; . == "create"))' <<<"$plan" >/dev/null; then
      echo "$vm is rebuilt, and $address is created for the new instance."
    else
      echo "::error::The plan rebuilds $vm but does not create $address for the new instance."
      failed=1
    fi
  done
done

exit "$failed"
