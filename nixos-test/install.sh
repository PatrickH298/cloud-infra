#!/bin/bash
# Turns the test VM into NixOS with nixos-anywhere, then reports what matters
# before the real VMs move: that it installs with 2 GB of RAM, that it comes
# back from a reboot, its firmware and disk, and how much memory it takes to
# evaluate a configuration there, as comin would.
#
# terraform/nixos-test.tf runs it once per instance, in the apply job. It
# needs Nix, jq, ssh, and AWS credentials that may call
# lightsail:GetInstanceAccessDetails (the apply role).
#
# No stored key: AWS signs a short-lived one for the stock Debian (what
# Lightsail's browser SSH uses). With it goes in a key made here, for this run
# alone, which the new system accepts for root until the checks are done.
# Every log here is public: print no key.
#
# Host keys are not checked. A VM minutes old has none to compare with, and
# nothing secret is sent to it.
# Much of this is meant to expand on the VM.
# shellcheck disable=SC2016
set -Eeuo pipefail
umask 077

vm=${1:?usage: install.sh <Lightsail instance name>}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

nix_flags=(--extra-experimental-features "nix-command flakes")
ssh_opts=(-o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10
  -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o LogLevel=ERROR
  -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no)

log() { printf '=== %s\n' "$*"; }
die() { printf '::error::%s\n' "$*"; exit 1; }

# wait_for <seconds> <command...>: until the command succeeds.
wait_for() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < deadline)) || return 1
    sleep 5
  done
}

# --- into the stock Debian ----------------------------------------------------
# Sets ip and user, and leaves AWS's key and its certificate in $work.
aws_login() {
  aws lightsail get-instance-access-details --instance-name "$vm" --protocol ssh \
    --output json >"$work/access.json" 2>"$work/access.err" || return 1
  ip=$(jq -r .accessDetails.ipAddress "$work/access.json")
  user=$(jq -r .accessDetails.username "$work/access.json")
  jq -r .accessDetails.privateKey "$work/access.json" >"$work/aws"
  # ssh finds the certificate by this name.
  jq -r .accessDetails.certKey "$work/access.json" >"$work/aws-cert.pub"
  ssh "${ssh_opts[@]}" -i "$work/aws" "$user@$ip" true 2>"$work/access.err"
}

log "waiting for $vm to answer SSH"
wait_for 300 aws_login || {
  cat "$work/access.err"
  die "$vm does not accept AWS's temporary key. If an earlier run installed NixOS on it, replace the instance."
}

ssh-keygen -q -t ed25519 -N '' -C nixos-test -f "$work/key"
ssh "${ssh_opts[@]}" -i "$work/aws" "$user@$ip" 'umask 077; mkdir -p ~/.ssh; cat >>~/.ssh/authorized_keys' <"$work/key.pub"
debian() { ssh "${ssh_opts[@]}" -i "$work/key" "$user@$ip" "$@"; }
nixos() { ssh "${ssh_opts[@]}" -i "$work/key" "root@$ip" "$@"; }

log "the VM as Lightsail made it, at $ip"
debian bash -s <<'REMOTE'
# First boot may still be installing packages.
timeout 300 cloud-init status --wait </dev/null >/dev/null 2>&1
. /etc/os-release
echo "system:   $PRETTY_NAME, kernel $(uname -r)"
echo "platform: $(systemd-detect-virt)"
[ -d /sys/firmware/efi ] && echo "firmware: UEFI" || echo "firmware: BIOS"
free -m
lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS
# nixos-anywhere packs its installer's initrd with cpio.
command -v cpio >/dev/null || { sudo apt-get -q update && sudo apt-get -qy install cpio; }
REMOTE

# --- the install --------------------------------------------------------------
disk=$(debian 'lsblk -no PKNAME "$(findmnt -no SOURCE /)" | head -n1')
[[ $disk == nvme0n1 || $disk == xvda ]] || die "the system disk is \"$disk\": flake.nix has no configuration for it"

# Root's key for the checks below, gone at their end.
install -d -m 0755 "$work/extra"
install -d -m 0700 "$work/extra/root" "$work/extra/root/.ssh"
install -m 0600 "$work/key.pub" "$work/extra/root/.ssh/authorized_keys"

log "nixos-anywhere, onto /dev/$disk"
started=$SECONDS
nix "${nix_flags[@]}" build --no-write-lock-file --out-link "$work/nixos-anywhere" "path:$here#nixos-anywhere"
# It waits forever for an installer that never comes up, so it gets a limit.
if ! timeout 1200 "$work/nixos-anywhere/bin/nixos-anywhere" \
  --flake "path:$here#lightsail-test-$disk" \
  --extra-files "$work/extra" \
  -i "$work/key" \
  --target-host "$user@$ip"; then
  log "what answers at $ip now"
  debian '. /etc/os-release; echo "still $PRETTY_NAME"; uptime; cat ~/kexec/nixos-anywhere.log' ||
    nixos '. /etc/os-release; echo "$PRETTY_NAME ${VARIANT_ID:-}"; uptime; free -m; dmesg | tail -n 50' ||
    echo "nothing"
  die "nixos-anywhere failed"
fi

# --- the new system -----------------------------------------------------------
# The installer is NixOS too, and says so in VARIANT_ID.
installed() { nixos '. /etc/os-release; [ "$ID" = nixos ] && [ "${VARIANT_ID:-}" != installer ]' 2>/dev/null; }
wait_for 300 installed || die "the installed system does not answer SSH"
log "NixOS answers, $((SECONDS - started)) s after nixos-anywhere started"

log "rebooting it once more"
boot=$(nixos cat /proc/sys/kernel/random/boot_id)
nixos systemctl reboot || true
rebooted() {
  local now
  now=$(nixos cat /proc/sys/kernel/random/boot_id 2>/dev/null) && [[ -n $now && $now != "$boot" ]]
}
wait_for 300 rebooted || die "it did not come back from a reboot"

log "the installed system, after a reboot"
nixos bash -s <<'REMOTE'
timeout 120 systemctl is-system-running --wait
systemctl --failed --no-legend
echo "system:   NixOS $(nixos-version), kernel $(uname -r)"
[ -d /sys/firmware/efi ] && echo "firmware: UEFI" || echo "firmware: BIOS"
free -m
df -h / /boot
ip -brief address
curl -6 -fsS -o /dev/null --max-time 20 https://cache.nixos.org/nix-cache-info && echo "IPv6 out: works" || echo "IPv6 out: does not work"
REMOTE

# What comin does after each merge. The build finds everything in the store,
# so the peak is the evaluation's. Reported only: it decides nothing here.
log "evaluating this configuration on the VM"
nixos systemd-run --wait --pipe --collect -E HOME=/root -p RuntimeMaxSec=300 \
  /run/current-system/sw/bin/nix build --no-link --print-out-paths \
  "'github:PatrickH298/cloud-infra/${GITHUB_SHA:-main}?dir=nixos-test#nixosConfigurations.lightsail-test-$disk.config.system.build.toplevel'" 2>&1 ||
  echo "::warning::the evaluation failed"

nixos rm /root/.ssh/authorized_keys
log "done: ssh admin@$ip"
