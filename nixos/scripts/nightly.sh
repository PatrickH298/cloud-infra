# The nightly run (modules/nightly.nix, which sets units, prefix and
# keep_last):
#
#   1. pause comin, so no deployment starts a stack in the middle;
#   2. stop the stacks (or the services that keep state on /srv), back up /srv
#      with Borg, start them again;
#   3. delete the oldest archives, and the images no container uses;
#   4. resume comin, and reboot if the system now installed has another
#      kernel, initrd or modules than the running one.
#
# Whatever fails, the stacks start again. The run then fails at its end,
# which sends a Pushover, and does not reboot.
failed=()

# comin is paused only by this run, so a pause made by hand stays.
paused=0
stopped=0
finish() {
  local rc=$?
  if ((stopped)); then
    systemctl start "${units[@]}" || rc=1
  fi
  if ((paused)); then
    comin resume >/dev/null || rc=1
  fi
  exit "$rc"
}
trap finish EXIT

# Borg's exit status 1 is a warning (a file changed while it was read).
borg_ok() {
  local rc=0
  borg-run "$@" || rc=$?
  ((rc <= 1))
}

if comin suspend >/dev/null; then
  paused=1
else
  echo "comin was not paused: paused already, or not running" >&2
fi

echo "Stopping ${units[*]}"
stopped=1
systemctl stop "${units[@]}"

echo "Backing up /srv"
borg_ok create --stats --one-file-system --exclude-caches --exclude /srv/lost+found \
  --compression zstd,3 --lock-wait 600 "::$prefix-{now:%Y-%m-%dT%H:%M:%S}" /srv ||
  failed+=("the backup")

echo "Starting them again"
systemctl start "${units[@]}" || failed+=("starting ${units[*]}")
stopped=0

if ((${#failed[@]} == 0)); then
  echo "Keeping the newest $keep_last archives"
  if ! borg_ok prune --lock-wait 600 --keep-last "$keep_last" --glob-archives "$prefix-*" ||
    ! borg_ok compact --lock-wait 600; then
    failed+=("deleting old archives")
  fi
  # Images alone: a stack that is stopped keeps its containers and networks.
  # A VM without stacks has no Docker.
  if command -v docker >/dev/null; then
    docker image prune --all --force || failed+=("deleting old images")
  fi
fi

if ((${#failed[@]})); then
  printf 'Failed: %s\n' "${failed[@]}" >&2
  exit 1
fi

for part in kernel initrd kernel-modules; do
  if [ "$(readlink -f "/run/booted-system/$part")" != "$(readlink -f "/run/current-system/$part")" ]; then
    echo "Rebooting for a new $part"
    systemctl reboot
    break
  fi
done
