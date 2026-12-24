#!/bin/bash
# Reboots a VM that was just installed, now that its data disk, its address
# and its firewall are in place, and waits until its ingress answers.
# terraform/nixos.tf runs it once per instance, in the apply job.
#
#   start.sh <VM> <its static IPv4 address>
#
# The reboot is AWS's: the new system accepts no key but admin's. It needs
# curl and AWS credentials that may call lightsail:RebootInstance.
set -euo pipefail

vm=${1:?usage: start.sh <VM> <IPv4 address>}
ip=${2:?usage: start.sh <VM> <IPv4 address>}

echo "=== rebooting $vm"
aws lightsail reboot-instance --instance-name "$vm" --query 'operations[].status' --output text

# Traefik answers 404 by itself once it is up: any answer will do. -k: the
# certificate is not for an address.
echo "=== waiting for $vm's ingress at $ip"
deadline=$((SECONDS + 1200))
until curl -ks -o /dev/null --max-time 10 "https://$ip/"; do
  if ((SECONDS >= deadline)); then
    echo "::error::$vm's ingress does not answer after 20 minutes. Log in with ssh admin@$ip and look at systemctl --failed."
    exit 1
  fi
  sleep 10
done
echo "=== $vm's ingress answers"
