#!/bin/bash
# Checks that a plan which rebuilds a VM also replaces what was attached to
# the old instance: the data disk's attachment, the static IP's attachment
# and the firewall. Lightsail drops all three with the old instance, but
# Terraform would keep them in its state and never attach them to the new
# one: the VM would come up without /srv, without its static IPv4 address
# and with Lightsail's default firewall, until a later apply noticed.
# replace_triggered_by in lightsail.tf ties them to the instance.
#
# Run from terraform/ after `terraform plan -out=tfplan`. It prints resource
# addresses only, never values.
set -euo pipefail

plan=$(terraform show -json "${1:-tfplan}")

# The VMs (for_each keys) whose instance the plan replaces.
mapfile -t rebuilt < <(jq -r '.resource_changes[]? | select(.type == "aws_lightsail_instance" and (.change.actions | sort) == ["create", "delete"]) | .index' <<<"$plan")

if [ "${#rebuilt[@]}" -eq 0 ]; then
  echo "The plan rebuilds no VM."
  exit 0
fi

failed=0
for vm in "${rebuilt[@]}"; do
  for resource in aws_lightsail_disk_attachment.data aws_lightsail_static_ip_attachment.vm aws_lightsail_instance_public_ports.vm; do
    address="${resource}[\"${vm}\"]"
    if jq -e --arg address "$address" '.resource_changes[]? | select(.address == $address and (.change.actions | sort) == ["create", "delete"])' <<<"$plan" >/dev/null; then
      echo "$vm is rebuilt, and $address is replaced with it."
    else
      echo "::error::The plan rebuilds $vm but does not replace $address, which Lightsail drops with the old instance."
      failed=1
    fi
  done
done

exit "$failed"
