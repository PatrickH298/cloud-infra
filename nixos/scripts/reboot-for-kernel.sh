for part in kernel initrd kernel-modules; do
  if [ "$(readlink -f "/run/booted-system/$part")" != "$(readlink -f "/run/current-system/$part")" ]; then
    echo "Rebooting for a new $part"
    systemctl reboot
    break
  fi
done
