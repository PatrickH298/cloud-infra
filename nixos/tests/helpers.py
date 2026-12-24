# Put before each VM test's script (ip-valet.nix, authentik.nix, headscale.nix).
def containers():
    """Each container's id, by project and service."""
    out = machine.succeed(
        "docker ps --format '{{.Label \"com.docker.compose.project\"}}/{{.Label \"com.docker.compose.service\"}} {{.ID}}'"
    )
    return dict(line.split() for line in out.splitlines())


def archives():
    return machine.succeed("borg-run list --short").split()


def pushes():
    return int(machine.succeed("cat /var/log/stand-in.log 2>/dev/null | grep -c 'POST /pushover .*encrypted=1' || true"))


def attach_data_disk():
    """The data disk of a VM that ran before: its key, and a volume with a file in it."""
    machine.succeed(
        "mkfs.ext4 -q -L srv-data /dev/vdb",
        "mkdir -p /mnt",
        "mount /dev/vdb /mnt",
        "install -d -m 0700 /mnt/secrets",
        "install -m 0400 /etc/test/age.key /mnt/secrets/age.key",
        "install -d -o 65532 /mnt/docker/volumes/ingress_state/_data",
        "touch /mnt/docker/volumes/ingress_state/_data/from-before",
        "umount /mnt",
    )


