#!/bin/bash
# First boot of a VM managed by infra-ansible: the two users it logs in as,
# and nothing else. cloud-init runs it once, from the instance's user_data
# (terraform/user_data.tf). Pi's setup run does the rest from scratch: the
# data disk, Docker, updates, the stacks (infra-ansible's README, "A new or
# rebuilt cloud VM"). infra-ansible's bootstrap/first-login.sh does the same
# for hosts at home; its users and sshd roles replace everything written here.
#
#   - admin (uid 1500) and ansible (uid 1501): no password, passwordless sudo.
#     Debian's image creates admin as uid 1000, which is authentik's: it moves
#     to 1500, so no container's uid maps to an account with sudo.
#   - their keys from ssh-pubkeys (current-workstations/ for admin,
#     automation/ for ansible, Pi's key), downloaded now: keys never travel in
#     user_data, so a key change never rebuilds a VM.
#   - sshd: keys only, from /etc/ssh/authorized_keys/<user>; these two users
#     only; no root; Lightsail's default key and browser-SSH CA ignored.
#
# Argument: the VM's generation (terraform/main.tf), logged only: bumping it
# changes user_data, which rebuilds the VM.
#
# Every key is read and checked before anything changes: if ssh-pubkeys is
# unreachable or lacks keys (Pi's key goes in automation/ before a VM is built
# for infra-ansible), the VM stays as Lightsail made it, the log says why, and
# `sudo /usr/local/sbin/first-boot` runs it again once that is fixed.
# KEYS_DIR=<dir> reads keys from <dir> instead of downloading (tests).
set -Eeuo pipefail
umask 022

readonly KEYS_TARBALL=https://codeload.github.com/PatrickH298/ssh-pubkeys/tar.gz/refs/heads/main
readonly LOG=/var/log/first-boot.log

exec > >(tee -a "$LOG") 2>&1
# To stderr: keys_of returns keys on stdout.
log() { printf '%s first-boot: %s\n' "$(date -Is)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
trap 'die "line $LINENO failed"' ERR
[[ $EUID -eq 0 ]] || die "run as root"
log "generation ${1:-?}"

# --- keys --------------------------------------------------------------------
# The network may come up a little after cloud-init: retry for ten minutes.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
keys_dir=${KEYS_DIR:-}
if [[ -z $keys_dir ]]; then
  for attempt in $(seq 1 60); do
    if curl -fsSL --proto '=https' --max-time 60 "$KEYS_TARBALL" | tar -xz -C "$tmp" --strip-components=1; then
      break
    fi
    ((attempt < 60)) || die "could not download ssh-pubkeys"
    sleep 10
  done
  keys_dir=$tmp
fi

# Prints the valid keys of <dir>/*.pub; fails if there is none or one is invalid.
keys_of() {
  local dir=$1 keys
  shopt -s nullglob
  local files=("$dir"/*.pub)
  shopt -u nullglob
  ((${#files[@]})) || die "no keys in ssh-pubkeys/${dir##*/}"
  keys=$(cat "${files[@]}" | tr -d '\r' | grep -vE '^[[:space:]]*(#|$)')
  [[ $(ssh-keygen -l -f /dev/stdin <<<"$keys" | wc -l) -eq $(grep -c . <<<"$keys") ]] \
    || die "a line in ssh-pubkeys/${dir##*/}/*.pub is not a valid key"
  printf '%s\n' "$keys"
}

# --- users -------------------------------------------------------------------
# <user> <uid>: creates it, or moves the image's account of that name to uid.
ensure_user() {
  local user=$1 uid=$2 old_uid old_gid
  if ! id "$user" >/dev/null 2>&1; then
    getent group "$user" >/dev/null || groupadd -g "$uid" "$user"
    useradd -m -u "$uid" -g "$user" -s /bin/bash "$user"
    log "created $user (uid $uid)"
    return
  fi
  old_uid=$(id -u "$user")
  old_gid=$(id -g "$user")
  [[ $old_uid == "$uid" ]] && return
  getent passwd "$uid" >/dev/null && die "uid $uid is taken by $(getent passwd "$uid" | cut -d: -f1)"
  pgrep -u "$old_uid" >/dev/null && die "$user (uid $old_uid) has running processes: cannot move it to $uid"
  # usermod moves the home directory's files to the new uid.
  usermod -u "$uid" "$user"
  if [[ $(getent group "$user" | cut -d: -f3) == "$old_gid" ]] && ! getent group "$uid" >/dev/null; then
    groupmod -g "$uid" "$user"
    find "/home/$user" -xdev -gid "$old_gid" -exec chgrp -h "$user" {} + \
      || log "WARNING: some files in /home/$user keep gid $old_gid"
  fi
  log "moved $user from uid $old_uid to $uid"
}

readonly accounts=(admin:1500:current-workstations ansible:1501:automation)
declare -A keys
for entry in "${accounts[@]}"; do
  IFS=: read -r user _ dir <<<"$entry"
  keys[$user]=$(keys_of "$keys_dir/$dir")
done

install -d -m 0755 /etc/ssh/authorized_keys
for entry in "${accounts[@]}"; do
  IFS=: read -r user uid dir <<<"$entry"
  ensure_user "$user" "$uid"
  # No password at all: "*" matches nothing, and unlike a locked ("!")
  # password it cannot stop key logins.
  usermod -p '*' -s /bin/bash -aG sudo "$user"
  printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$user" >"/etc/sudoers.d/10-$user.new"
  chmod 0440 "/etc/sudoers.d/10-$user.new"
  visudo -cqf "/etc/sudoers.d/10-$user.new"
  mv -f "/etc/sudoers.d/10-$user.new" "/etc/sudoers.d/10-$user"
  { echo "# first-boot from ssh-pubkeys/$dir; infra-ansible replaces this file."; printf '%s\n' "${keys[$user]}"; } \
    >"/etc/ssh/authorized_keys/$user"
  chmod 0644 "/etc/ssh/authorized_keys/$user"
  log "$user: $(grep -vc '^#' "/etc/ssh/authorized_keys/$user") key(s)"
done

# --- sshd --------------------------------------------------------------------
# sshd uses the first value it reads for a setting, and Debian's sshd_config
# includes sshd_config.d/*.conf first: this file wins over the lines Lightsail
# adds for its browser SSH. infra-ansible's sshd role removes it.
cat >/etc/ssh/sshd_config.d/00-user-data.conf <<'CONF'
# first-boot (cloud-infra): keys only, from /etc/ssh/authorized_keys/<user>,
# admin and ansible only. infra-ansible's sshd settings replace this file.
AuthorizedKeysFile /etc/ssh/authorized_keys/%u
AllowUsers admin ansible
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
TrustedUserCAKeys none
CONF
sshd -t
systemctl reload ssh.service 2>/dev/null || systemctl restart ssh.service
log "done: from Pi, infra-run setup <vm>"
