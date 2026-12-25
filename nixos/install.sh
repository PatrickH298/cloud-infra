#!/bin/bash
# Turns a new Lightsail VM, as Debian, into the NixOS system this flake names
# after it, with nixos-anywhere. terraform/nixos.tf runs it once per instance,
# in the apply job, before the data disk is attached. Everything on the system
# disk is replaced.
#
#   install.sh <VM> <its name in Lightsail>
#
# It needs Nix, jq, ssh, and AWS credentials that may call
# lightsail:GetInstanceAccessDetails (the apply role). The apply job has built
# the system already (ci/build-nixos.sh).
#
# No stored key: AWS signs a short-lived one for the stock Debian (what
# Lightsail's browser SSH uses), and that is all it takes. The new system
# accepts admin's keys alone. Every log here is public: print no key.
#
# Host keys are not checked: a VM minutes old has none to compare with, and
# nothing secret is sent to it.
set -Eeuo pipefail
umask 077

vm=${1:?usage: install.sh <VM> <its name in Lightsail>}
instance=${2:?usage: install.sh <VM> <its name in Lightsail>}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

ssh_opts=(-o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10
  -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o LogLevel=ERROR
  -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no)

log() { printf '=== %s\n' "$*"; }
die() { printf '::error::%s\n' "$*"; exit 1; }

nix_flags=(--extra-experimental-features "nix-command flakes")

nix "${nix_flags[@]}" build --no-write-lock-file --out-link "$work/nixos-anywhere" "path:$here#nixos-anywhere"

# Sets ip and user, and leaves AWS's key and its certificate in $work.
aws_login() {
  aws lightsail get-instance-access-details --instance-name "$instance" --protocol ssh \
    --output json >"$work/access.json" 2>"$work/access.err" || return 1
  ip=$(jq -r .accessDetails.ipAddress "$work/access.json")
  user=$(jq -r .accessDetails.username "$work/access.json")
  jq -r .accessDetails.privateKey "$work/access.json" >"$work/aws"
  # ssh finds the certificate by this name.
  jq -r .accessDetails.certKey "$work/access.json" >"$work/aws-cert.pub"
  ssh "${ssh_opts[@]}" -i "$work/aws" "$user@$ip" true 2>"$work/access.err"
}

log "waiting for $vm to answer SSH"
deadline=$((SECONDS + 300))
until aws_login; do
  ((SECONDS < deadline)) || {
    cat "$work/access.err"
    die "$vm does not accept AWS's temporary key. If an earlier apply installed NixOS on it already, bump its generation in terraform/main.tf to start over."
  }
  sleep 5
done

# nixos-anywhere's own key, for this run: AWS's certificate expires.
ssh-keygen -q -t ed25519 -N '' -C install -f "$work/key"
ssh "${ssh_opts[@]}" -i "$work/aws" "$user@$ip" 'umask 077; mkdir -p ~/.ssh; cat >>~/.ssh/authorized_keys' <"$work/key.pub"
debian() { ssh "${ssh_opts[@]}" -i "$work/key" "$user@$ip" "$@"; }

log "checking $vm's disks"
debian bash -s <<'REMOTE'
set -e
# First boot may still be installing packages.
timeout 300 cloud-init status --wait </dev/null >/dev/null 2>&1 || true
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS
# nixos-anywhere packs its installer's initrd with cpio.
command -v cpio >/dev/null || { sudo apt-get -q update && sudo apt-get -qy install cpio; } </dev/null >/dev/null
REMOTE
# The disk modules/system-disk.nix partitions. A second one would be the data
# disk, which must not be there yet.
disks=$(debian lsblk -dno NAME,TYPE | awk '$2 == "disk" { print $1 }')
[[ $disks == nvme0n1 ]] || die "expected the system disk alone, as nvme0n1, and found: ${disks//$'\n'/ }"

log "nixos-anywhere"
# It waits forever for an installer that never comes up, so it gets a limit.
timeout 1500 "$work/nixos-anywhere/bin/nixos-anywhere" \
  --flake "path:$here#$vm" \
  -i "$work/key" \
  --target-host "$user@$ip" ||
  die "nixos-anywhere failed. Bump $vm's generation in terraform/main.tf to start over from a new instance."
log "installed: $vm is booting NixOS"
