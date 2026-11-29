#!/bin/bash
# First-boot setup of a VM: everything the host itself needs, once.
#
# Terraform embeds this file, ssh-keys-sync and /etc/host/host.conf in the
# instance's user_data (terraform/user_data.tf); cloud-init runs it once per
# instance. Changing any of them replaces the VM, which comes back from the
# data disk at /srv. stack-sync is not embedded: it runs from the VM's
# checkout of cloud-infra (step 8).
#
# Safe to run again by hand (sudo host-bootstrap): every step checks before it
# changes anything, and the data disk is formatted only when it is blank.
#
# Steps:
#   1. data disk at /srv (by label; formatted only when it has no signature)
#   2. hostname, time zone, swap
#   3. packages, full upgrade
#   4. Docker Engine from Docker's apt repository; named volumes on /srv
#   5. admin user, other login users disabled, passwordless sudo for admin
#   6. sshd: keys only, admin only, keys from /etc/ssh/authorized_keys/%u,
#      no Lightsail browser-SSH CA
#   7. unattended-upgrades: every update, Docker's repository too, autoremove,
#      autoclean, reboot in this host's window
#   8. the stack-sync launcher; ssh-keys-sync and stack-sync timers
set -Eeuo pipefail
umask 022

readonly CONF=/etc/host/host.conf
readonly LOG=/var/log/host-bootstrap.log
readonly DATA_LABEL=srv-data
readonly ADMIN_USER=admin
# Outside the uids containers commonly run as (1000 is authentik's), so no
# container process maps to the user that has sudo.
readonly ADMIN_UID=1500
# Docker's release signing key (https://download.docker.com/linux/debian/gpg).
readonly DOCKER_KEY_FPR=9DC858229FC7DD38854AE2D88D81803C0EBFCD88

exec > >(tee -a "$LOG") 2>&1
# To stderr: some functions return values on stdout.
log() { printf '%s host-bootstrap: %s\n' "$(date -Is)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR

[[ $EUID -eq 0 ]] || die "run as root"
[[ -r $CONF ]] || die "$CONF is missing (it comes from Terraform user_data)"
# shellcheck source=/dev/null
. "$CONF"
for v in HOST_ROLE HOST_NAME TIMEZONE REBOOT_TIME KEYS_URL CONFIG_REPO CONFIG_REF; do
  [[ -n ${!v:-} ]] || die "$v is not set in $CONF"
done

export DEBIAN_FRONTEND=noninteractive
apt_get() {
  apt-get -q -y -o DPkg::Lock::Timeout=600 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

# Writes stdin to a file only when the content differs, so re-runs touch
# nothing. Returns 0 when it changed the file.
write_file() { # <path> <mode>
  local path=$1 mode=$2 tmp
  tmp=$(mktemp)
  cat >"$tmp"
  if [[ -f $path ]] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    chmod "$mode" "$path"
    return 1
  fi
  install -D -m "$mode" "$tmp" "$path"
  rm -f "$tmp"
  log "wrote $path"
}

log "starting: role $HOST_ROLE, host $HOST_NAME"

# --- 1. data disk -------------------------------------------------------------
# The disk outlives the VM (prevent_destroy in Terraform). Terraform attaches
# it after the instance is running, so wait for it. A disk is formatted only
# if it carries no signature at all; one with an unexpected filesystem stops
# the bootstrap instead of being touched.

root_disk() {
  local src
  src=$(findmnt -no SOURCE /)
  lsblk -no PKNAME "$src" 2>/dev/null | head -n1 || true
}

# Only what Lightsail block storage can look like: an NVMe (Nitro) or Xen/SCSI
# disk of at least Lightsail's smallest size. Never zram, loop or the like.
readonly DISK_NAME_RE='^/dev/(nvme[0-9]+n[0-9]+|xvd[a-z]+|sd[a-z]+)$'
readonly DISK_MIN_BYTES=$((8 * 1024 * 1024 * 1024))

blank_candidates() {
  local root name type size
  root=$(root_disk)
  while read -r name type size; do
    [[ $type == disk && $name =~ $DISK_NAME_RE ]] || continue
    ((size >= DISK_MIN_BYTES)) || continue
    [[ ${name##*/} == "$root" ]] && continue
    # no partitions, nothing mounted, no signature of any kind
    [[ $(lsblk -nro NAME "$name" | wc -l) -eq 1 ]] || continue
    [[ -z $(lsblk -nro MOUNTPOINTS "$name" | tr -d '[:space:]') ]] || continue
    if blkid -p "$name" >/dev/null 2>&1; then
      log "disk $name has a signature but not the label $DATA_LABEL: leaving it alone"
      continue
    fi
    echo "$name"
  done < <(lsblk -dpbno NAME,TYPE,SIZE)
}

find_data_disk() {
  local deadline=$((SECONDS + 1800)) dev candidates
  while ((SECONDS < deadline)); do
    udevadm settle 2>/dev/null || true
    dev=$(blkid -L "$DATA_LABEL" 2>/dev/null || true)
    if [[ -n $dev ]]; then
      echo "$dev"
      return 0
    fi
    mapfile -t candidates < <(blank_candidates)
    if ((${#candidates[@]} == 1)); then
      log "formatting blank disk ${candidates[0]} as ext4, label $DATA_LABEL"
      mkfs.ext4 -q -m 1 -L "$DATA_LABEL" "${candidates[0]}" >&2
      udevadm settle 2>/dev/null || true
      echo "${candidates[0]}"
      return 0
    elif ((${#candidates[@]} > 1)); then
      die "several blank disks (${candidates[*]}): not guessing which is the data disk"
    fi
    log "waiting for the data disk to be attached"
    sleep 10
  done
  die "no data disk after 30 minutes"
}

setup_data_disk() {
  if findmnt -n /srv >/dev/null; then
    log "/srv already mounted"
  else
    find_data_disk >/dev/null
  fi

  # nofail: a missing disk must not stop the VM from booting (sshd still
  # starts); Docker requires the mounts, so nothing that writes to /srv runs.
  if ! grep -q "^LABEL=$DATA_LABEL " /etc/fstab; then
    printf 'LABEL=%s /srv ext4 defaults,noatime,nofail,x-systemd.device-timeout=10min 0 2\n' \
      "$DATA_LABEL" >>/etc/fstab
    log "added /srv to /etc/fstab"
  fi
  if ! grep -q '^/srv/docker/volumes ' /etc/fstab; then
    printf '%s\n' '/srv/docker/volumes /var/lib/docker/volumes none bind,nofail,x-systemd.requires-mounts-for=/srv 0 0' \
      >>/etc/fstab
    log "added the Docker volumes bind mount to /etc/fstab"
  fi
  systemctl daemon-reload

  install -d -m 0755 /srv
  findmnt -n /srv >/dev/null || mount /srv
  install -d -m 0711 /srv/docker
  install -d -m 0701 /srv/docker/volumes
  [[ -d /srv/secrets ]] || install -d -m 0700 /srv/secrets
  install -d -m 0755 /var/lib/docker
  install -d -m 0701 /var/lib/docker/volumes
  if ! findmnt -n /var/lib/docker/volumes >/dev/null; then
    if systemctl is-active -q docker.service; then
      die "Docker is running without its volumes on /srv: stop it before re-running"
    fi
    mount /var/lib/docker/volumes
  fi
  log "data disk mounted at /srv, Docker volumes at /srv/docker/volumes"
}

# --- 2. hostname, time zone, swap -------------------------------------------------

setup_system() {
  # cloud-init would otherwise reset the hostname from metadata on every boot,
  # and rewrite /etc/hosts with that name (sudo then cannot resolve ours).
  write_file /etc/cloud/cloud.cfg.d/99-host.cfg 0644 <<'EOF' || true
# host-bootstrap: keep the hostname and /etc/hosts set below.
preserve_hostname: true
manage_etc_hosts: false
EOF
  if [[ $(hostnamectl --static 2>/dev/null || hostname) != "$HOST_NAME" ]]; then
    if hostnamectl set-hostname "$HOST_NAME"; then
      log "hostname set to $HOST_NAME"
    else
      log "WARNING: could not set the hostname to $HOST_NAME"
    fi
  fi
  if ! grep -qE "^127\.0\.1\.1[[:space:]]+$HOST_NAME\$" /etc/hosts; then
    # Rewritten in place, not replaced: /etc/hosts may be a mount.
    { grep -vE '^127\.0\.1\.1[[:space:]]' /etc/hosts || true; printf '127.0.1.1 %s\n' "$HOST_NAME"; } >/etc/hosts.host-bootstrap
    cat /etc/hosts.host-bootstrap >/etc/hosts
    rm -f /etc/hosts.host-bootstrap
  fi

  # Local time: the apt and reboot windows below are wall-clock times here.
  if [[ $(timedatectl show -p Timezone --value 2>/dev/null) != "$TIMEZONE" ]]; then
    timedatectl set-timezone "$TIMEZONE"
    log "time zone set to $TIMEZONE"
  fi

  # A little swap on the system disk, so a memory spike (an upgrade, a
  # migration) slows the VM down instead of OOM-killing Postgres. Useful, not
  # essential: a failure here only warns.
  if [[ ! -f /swapfile ]]; then
    if fallocate -l 2G /swapfile && chmod 0600 /swapfile && mkswap -q /swapfile; then
      log "created /swapfile (2 GiB)"
    else
      rm -f /swapfile
      log "WARNING: could not create /swapfile; continuing without swap"
    fi
  fi
  if [[ -f /swapfile ]]; then
    grep -q '^/swapfile ' /etc/fstab || printf '/swapfile none swap sw 0 0\n' >>/etc/fstab
    swapon --show=NAME --noheadings | grep -qx /swapfile || swapon /swapfile \
      || log "WARNING: could not enable /swapfile"
  fi
  write_file /etc/sysctl.d/60-swappiness.conf 0644 <<'EOF' && sysctl -q -p /etc/sysctl.d/60-swappiness.conf || true
# host-bootstrap: use swap only under memory pressure.
vm.swappiness = 10
EOF
}

# --- 3. packages ---------------------------------------------------------------

setup_packages() {
  apt_get update
  apt_get install ca-certificates curl gnupg git jq tmux unattended-upgrades
  apt_get dist-upgrade
  apt_get autoremove --purge
}

# --- 4. Docker -----------------------------------------------------------------
# https://docs.docker.com/engine/install/debian/#install-using-the-repository

setup_docker() {
  local conflicting pkg arch codename key tmp
  conflicting=()
  for pkg in docker.io docker-compose docker-doc docker-buildx podman-docker containerd runc; do
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed' && conflicting+=("$pkg")
  done
  if ((${#conflicting[@]})); then
    log "removing conflicting packages: ${conflicting[*]}"
    apt_get remove "${conflicting[@]}"
  fi

  key=/etc/apt/keyrings/docker.asc
  if [[ ! -s $key ]]; then
    install -m 0755 -d /etc/apt/keyrings
    tmp=$(mktemp)
    curl -fsSL --retry 5 https://download.docker.com/linux/debian/gpg -o "$tmp"
    gpg --show-keys --with-colons "$tmp" 2>/dev/null | grep -q "^fpr:::::::::$DOCKER_KEY_FPR:" \
      || die "Docker's apt key does not have the expected fingerprint $DOCKER_KEY_FPR"
    install -m 0644 "$tmp" "$key"
    rm -f "$tmp"
    log "installed Docker's apt key"
  fi

  arch=$(dpkg --print-architecture)
  # shellcheck source=/dev/null
  codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
  write_file /etc/apt/sources.list.d/docker.sources 0644 <<EOF || true
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: $codename
Components: stable
Architectures: $arch
Signed-By: $key
EOF

  # live-restore: containers keep running while the daemon restarts (an
  # unattended Docker upgrade). Logs rotate for containers that do not set
  # their own logging.
  write_file /etc/docker/daemon.json 0644 <<'EOF' || true
{
  "live-restore": true,
  "log-driver": "local",
  "log-opts": {
    "max-size": "10m",
    "max-file": "5"
  }
}
EOF

  # Docker must never start without the data disk: it would create empty
  # volumes on the system disk, and stacks would start on empty state.
  write_file /etc/systemd/system/docker.service.d/10-data-disk.conf 0644 <<'EOF' || true
[Unit]
RequiresMountsFor=/srv /var/lib/docker/volumes
EOF
  systemctl daemon-reload

  apt_get update
  apt_get install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable docker.service containerd.service
  # Picks up daemon.json if the package started Docker before it existed.
  systemctl restart docker.service
  docker version --format 'Docker {{.Server.Version}}' | while read -r line; do log "$line"; done
  docker compose version | while read -r line; do log "$line"; done
}

# --- 5. users ------------------------------------------------------------------

setup_users() {
  local uid gid name pw_uid shell

  if id "$ADMIN_USER" >/dev/null 2>&1; then
    uid=$(id -u "$ADMIN_USER")
    gid=$(id -g "$ADMIN_USER")
    if [[ $uid != "$ADMIN_UID" ]]; then
      if getent passwd "$ADMIN_UID" >/dev/null; then
        die "uid $ADMIN_UID is taken by $(getent passwd "$ADMIN_UID" | cut -d: -f1)"
      fi
      if pgrep -u "$uid" >/dev/null; then
        log "WARNING: $ADMIN_USER has running processes: keeping uid $uid"
      else
        usermod -u "$ADMIN_UID" "$ADMIN_USER"
        if [[ $(getent group "$ADMIN_USER" | cut -d: -f3) == "$gid" ]] && ! getent group "$ADMIN_UID" >/dev/null; then
          groupmod -g "$ADMIN_UID" "$ADMIN_USER"
          find "/home/$ADMIN_USER" -xdev -gid "$gid" -exec chgrp -h "$ADMIN_USER" {} + 2>/dev/null || true
        fi
        log "moved $ADMIN_USER from uid $uid to $ADMIN_UID"
      fi
    fi
  else
    getent group "$ADMIN_USER" >/dev/null || groupadd -g "$ADMIN_UID" "$ADMIN_USER"
    useradd -m -u "$ADMIN_UID" -g "$ADMIN_USER" -s /bin/bash "$ADMIN_USER"
    log "created user $ADMIN_USER"
  fi
  # No password at all: "*" matches nothing, and unlike a locked ("!")
  # password it cannot stop key logins.
  usermod -p '*' -s /bin/bash "$ADMIN_USER"
  usermod -aG sudo,docker "$ADMIN_USER"

  write_file /etc/sudoers.d/10-admin 0440 <<EOF || true
# host-bootstrap: $ADMIN_USER logs in with SSH keys only and has no password.
$ADMIN_USER ALL=(ALL:ALL) NOPASSWD: ALL
EOF
  visudo -cq -f /etc/sudoers.d/10-admin || die "/etc/sudoers.d/10-admin does not parse"

  # Keys live in /etc/ssh/authorized_keys/ (sshd below); none in homes.
  rm -f "/home/$ADMIN_USER/.ssh/authorized_keys" "/home/$ADMIN_USER/.ssh/authorized_keys2"

  # Every other login account (uid 1000-59999), such as a default user from
  # the image: disabled, not deleted, so nothing that refers to it breaks.
  while IFS=: read -r name _ pw_uid _ _ _ shell; do
    ((pw_uid >= 1000 && pw_uid < 60000)) || continue
    [[ $name == "$ADMIN_USER" ]] && continue
    if [[ $shell != /usr/sbin/nologin ]] || ! passwd -S "$name" 2>/dev/null | grep -qE "^$name L"; then
      usermod -L -e 1 -s /usr/sbin/nologin "$name"
      rm -f "$(getent passwd "$name" | cut -d: -f6)/.ssh/authorized_keys"
      log "disabled user $name (uid $pw_uid)"
    fi
  done < <(getent passwd)

  passwd -l root >/dev/null
}

# --- 6. sshd -------------------------------------------------------------------
# sshd uses the first value it reads for a setting, and Debian's sshd_config
# includes sshd_config.d/*.conf first: this file wins over anything below it,
# including the TrustedUserCAKeys line Lightsail adds for browser SSH.

setup_sshd() {
  install -d -m 0755 /etc/ssh/authorized_keys
  [[ -e /etc/ssh/authorized_keys/$ADMIN_USER ]] || install -m 0644 /dev/null "/etc/ssh/authorized_keys/$ADMIN_USER"

  write_file /etc/ssh/sshd_config.d/00-host.conf 0644 <<EOF || true
# host-bootstrap: SSH keys only, $ADMIN_USER only. Its keys come from the
# cloud-infra repository through ssh-keys-sync, into a root-owned file.
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
HostbasedAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
AuthorizedKeysFile /etc/ssh/authorized_keys/%u
# No certificate authorities: this turns off Lightsail's browser-based SSH.
TrustedUserCAKeys none
AuthorizedPrincipalsFile none
AllowUsers $ADMIN_USER
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
EOF
  rm -f /etc/ssh/lightsail_instance_ca.pub
  sed -i -E '/^[[:space:]]*(TrustedUserCAKeys|AuthorizedPrincipalsFile)[[:space:]]/d' /etc/ssh/sshd_config

  if ! sshd -t; then
    mv /etc/ssh/sshd_config.d/00-host.conf /etc/ssh/sshd_config.d/00-host.conf.rejected
    die "sshd rejected the configuration (kept as 00-host.conf.rejected); sshd left unchanged"
  fi
  systemctl reload ssh.service 2>/dev/null || systemctl restart ssh.service
  log "sshd: keys only, $ADMIN_USER only, no CA"
}

# --- 7. unattended-upgrades ----------------------------------------------------

setup_upgrades() {
  # Debian's 50unattended-upgrades already allows the release itself (point
  # releases) and -security; lists in later files add to it.
  write_file /etc/apt/apt.conf.d/52unattended-upgrades-host 0644 <<EOF || true
// host-bootstrap: every update, not only security ones.
Unattended-Upgrade::Origins-Pattern {
        "origin=Debian,codename=\${distro_codename}-updates";
        // Docker's repository has no Codename field: match its suite.
        "origin=Docker,label=Docker CE,suite=\${distro_codename}";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "$REBOOT_TIME";
Unattended-Upgrade::SyslogEnable "true";
// Keep local configuration files on upgrades instead of waiting for an answer.
Dpkg::Options {
        "--force-confdef";
        "--force-confold";
};
EOF
  write_file /etc/apt/apt.conf.d/20auto-upgrades 0644 <<'EOF' || true
// host-bootstrap: refresh, download and upgrade daily; clean the cache.
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "1";
APT::Periodic::CleanInterval "7";
EOF
  # Upgrades shortly before the reboot window, so a reboot they need happens
  # the same night.
  write_file /etc/systemd/system/apt-daily.timer.d/10-host.conf 0644 <<'EOF' || true
[Timer]
OnCalendar=
OnCalendar=*-*-* 03:00
RandomizedDelaySec=30min
EOF
  write_file /etc/systemd/system/apt-daily-upgrade.timer.d/10-host.conf 0644 <<'EOF' || true
[Timer]
OnCalendar=
OnCalendar=*-*-* 04:00
RandomizedDelaySec=10min
EOF
  systemctl daemon-reload
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
  log "unattended-upgrades: every update, reboot at $REBOOT_TIME ($TIMEZONE)"
}

# --- 8. stack-sync and the timers -------------------------------------------------

setup_timers() {
  # The stack-sync command: fetches cloud-infra and runs host/stack-sync.sh
  # from it, holding the lock throughout. Only this launcher is fixed at
  # first boot; stack-sync itself updates with the repository.
  write_file /usr/local/sbin/stack-sync 0755 <<'EOF' || true
#!/bin/bash
# stack-sync launcher, installed by host-bootstrap. Fetches the cloud-infra
# repository (CONFIG_REPO at CONFIG_REF, /etc/host/host.conf) and runs
# host/stack-sync.sh from it: `stack-sync help` there explains the commands.
set -euo pipefail
. /etc/host/host.conf
dir=/var/lib/stack-sync/config
export GIT_TERMINAL_PROMPT=0 HOME=${HOME:-/root}
[[ $EUID -eq 0 ]] || { echo "stack-sync: run as root (sudo stack-sync ...)" >&2; exit 1; }
if [[ ${1:-run} == run ]]; then
  install -d -m 0700 /var/lib/stack-sync
  exec 9>/run/stack-sync.lock
  flock -n 9 || { echo "stack-sync: another run is in progress" >&2; exit 0; }
  export STACK_SYNC_LOCKED=1
  if [[ ! -d $dir/.git ]]; then
    rm -rf "$dir"
    git init -q "$dir"
    git -C "$dir" remote add origin "$CONFIG_REPO"
  fi
  git -C "$dir" remote set-url origin "$CONFIG_REPO"
  if timeout 300 git -C "$dir" fetch -q --depth 1 --no-tags origin "$CONFIG_REF"; then
    git -C "$dir" -c advice.detachedHead=false checkout -q --force --detach FETCH_HEAD
  else
    echo "stack-sync: could not fetch $CONFIG_REPO; using the copy already here" >&2
  fi
fi
[[ -f $dir/host/stack-sync.sh ]] || { echo "stack-sync: no copy of $CONFIG_REPO yet" >&2; exit 1; }
exec bash "$dir/host/stack-sync.sh" "${@:-run}"
EOF

  write_file /etc/systemd/system/ssh-keys-sync.service 0644 <<'EOF' || true
[Unit]
Description=Install admin's SSH keys from the cloud-infra repository
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ssh-keys-sync
EOF
  write_file /etc/systemd/system/ssh-keys-sync.timer 0644 <<'EOF' || true
[Unit]
Description=Install admin's SSH keys from the cloud-infra repository, regularly

[Timer]
OnBootSec=30s
OnUnitActiveSec=10min
RandomizedDelaySec=30s

[Install]
WantedBy=timers.target
EOF
  write_file /etc/systemd/system/stack-sync.service 0644 <<'EOF' || true
[Unit]
Description=Deploy this VM's Docker Compose stacks from GitHub
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/stack-sync run
# authentik's first start applies every migration.
TimeoutStartSec=45min
EOF
  write_file /etc/systemd/system/stack-sync.timer 0644 <<'EOF' || true
[Unit]
Description=Deploy this VM's Docker Compose stacks from GitHub, regularly

[Timer]
OnBootSec=1min
OnUnitActiveSec=3min
RandomizedDelaySec=20s
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable ssh-keys-sync.timer stack-sync.timer
}

setup_data_disk
setup_system
setup_packages
setup_docker
setup_users
setup_timers
# Keys before sshd stops reading the home directory: on a fresh VM this
# installs the keys from the repository before anyone needs them.
/usr/local/sbin/ssh-keys-sync || log "WARNING: ssh-keys-sync failed; its timer retries every 10 minutes"
setup_sshd
setup_upgrades

if [[ -f /run/reboot-required ]]; then
  # The timers start after the reboot.
  log "updates need a reboot: rebooting in one minute"
  shutdown -r +1 "host-bootstrap: reboot for updates" || true
else
  systemctl start ssh-keys-sync.timer stack-sync.timer
fi
log "done"
