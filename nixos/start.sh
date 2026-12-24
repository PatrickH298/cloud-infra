#!/bin/bash
# Reboots a VM that was just installed, now that its data disk, its address
# and its firewall are in place, and waits until port 80 answers: the ingress,
# or Headscale.
# terraform/nixos.tf runs it once per instance, in the apply job.
#
#   start.sh <VM> <its static IPv4 address>
#
# The reboot is AWS's: the new system accepts no key but admin's. It needs
# curl and AWS credentials that may call lightsail:RebootInstance.
set -euo pipefail

vm=${1:?usage: start.sh <VM> <IPv4 address>}
ip=${2:?usage: start.sh <VM> <IPv4 address>}

# Port 80, where Traefik and Headscale answer any request with a redirect to
# HTTPS. On 443 Traefik refuses a connection that does not name one of its
# sites (sniStrict).
answers() { curl -s -o /dev/null --max-time 10 "http://$ip/"; }

# Both run only with the data disk mounted. If one answers, the VM came up with
# its disk, or this is an apply after one that failed: a reboot would only take
# it down.
if answers; then
  echo "=== $vm answers already: no reboot"
  exit 0
fi

echo "=== rebooting $vm"
aws lightsail reboot-instance --instance-name "$vm" --query 'operations[].status' --output text

echo "=== waiting for $vm to answer at http://$ip/"
deadline=$((SECONDS + 1200))
until answers; do
  if ((SECONDS >= deadline)); then
    echo "::error::$vm does not answer after 20 minutes. Log in with ssh admin@$ip and look at systemctl --failed. A new VM waits for its data disk to be set up (nixos/README.md, \"A new VM\"): then re-run this job."
    exit 1
  fi
  sleep 10
done
echo "=== $vm answers"
