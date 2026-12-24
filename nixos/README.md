# NixOS on the cloud VMs

The whole system of each VM, as a flake. Terraform installs it once, when it creates the VM
([`terraform/nixos.tf`](../terraform/nixos.tf)); after that the VM keeps itself
at `main` of this repository. Nothing else changes a VM: no Ansible, no Pi.

**Merging deploys.** A minute after a merge, the VM builds `main` and switches
to it. CI builds it first, so merge only once it has passed.

**This repository is public.** Secrets are in it only as sops encrypts them
([Secrets](#secrets)).

| Path | What it is |
| --- | --- |
| `hosts/<vm>/` | What one VM has of its own: its name, its stacks, their secrets, its backup repository |
| `modules/` | What every VM has, one file for each subject. Each says why it is as it is |
| `docs/` | The ingress: [what it does](docs/ingress.md), [putting a service behind it](docs/adding-a-service.md), [operating it](docs/operations.md) |
| `stacks/` | The compose stacks: [`authentik`](stacks/authentik/README.md), [`ip-valet`](stacks/ip-valet/README.md), and the ingress (Traefik and CrowdSec) |
| `secrets/<vm>.yaml` | The VM's secrets, encrypted |
| `scripts/` | The nightly run, and the encrypted Pushover messages |
| `tests/` | Each VM's configuration in a VM: the first boots, the secrets, the nightly run, the alerts. And the ingress with its real images |
| `install.sh`, `start.sh` | What Terraform runs on a new VM |

The VMs are ip-valet (it calls itself `bytebandit`) and authentik. Both ran
Debian until December 2026, managed by Ansible.

## How a VM runs

- **Deployments** (`modules/deploy.nix`): comin polls `main` every minute.
  It recreates only the containers whose configuration changed. A failed
  build or switch sends a Pushover, and the VM stays as it was.
- **The nightly run** (`modules/nightly.nix`), at 05:00 New York time: stops
  the stacks, backs up `/srv` with Borg, starts them again, and keeps the
  newest 30 archives. Then it reboots if a deployment brought a new kernel. If
  anything failed, it does not reboot, and sends a Pushover. authentik's is at
  04:30, so it is back up when ip-valet starts.
- **Updates** come from Renovate (`renovate.json`) as pull requests. Only the
  daily `flake.lock` update merges itself.
  - Once a day, if any flake input has moved, one pull request moves them all
    in `flake.lock`: NixOS's updates come that way. Renovate opens it between
    06:30 and 11:30 New York time, and merges it as soon as every CI check has
    passed, whatever the time. The merge applies no Terraform.
  - It opens in the morning to stay clear of the nightly runs. A run pauses
    comin, but that does not stop a switch already under way, which would
    start the stacks in the middle of the backup.
  - A new Docker restarts every stack: they stop, Docker restarts, and they
    start again in their order, so the VM's services are down for a few
    minutes. Any other switch recreates only the containers whose
    configuration changed. A new kernel waits for the nightly run's reboot.
  - Each image has its own pull request, for you to merge.
  - NixOS's next release (`nixos-27.05`) waits on the Dependency Dashboard
    issue until you tick it there. Its pull request may come without the
    `flake.lock` to match, which CI refuses: run `nix flake update nixpkgs`
    here, on its branch, and push the new `flake.lock`.
- **Alerts** (`modules/alerts.nix`): a Pushover, end-to-end encrypted, when a
  stack, the nightly run, Docker or comin fails. healthchecks.io notices a VM
  that is down.
- **State** is on the data disk, `/srv`, alone. The system disk can be thrown
  away.

On a VM (`ssh admin@bytebandit.holderhub.net`):

```bash
systemctl --failed
```

```bash
sudo comin status
```

```bash
systemctl status 'stack-*'
```

```bash
journalctl -u nightly --since yesterday
```

To run the backup now, `sudo systemctl start nightly`; to restart a stack with
new containers, `sudo systemctl restart stack-ip-valet`. `sudo comin suspend`
stops deployments, until `sudo comin resume` or a reboot.

## Secrets

`secrets/<vm>.yaml` is encrypted with [sops](https://github.com/getsops/sops)
to the age keys in [`.sops.yaml`](.sops.yaml): yours, and the VM's own. The VM
decrypts it at every boot and deployment into memory, and each stack's start
writes that stack's secrets to its files under `/srv/secrets`
(`modules/stacks.nix`).

Anyone can copy the encrypted file from a public repository and keep it, so
every key is post-quantum (`age-keygen -pq`; sops 3.13 or later). The VM's is
`/srv/secrets/age.key`, on the data disk: a rebuilt VM finds it there, and the
nightly backup has it.

`age-keygen -pq` makes one. A new VM's goes to that file, its public half into
`.sops.yaml`. Terraform refuses to install a VM whose secrets are not encrypted
to the key `.sops.yaml` names for it.

To change one, `sops secrets/ip-valet.yaml` in this directory, then commit and
merge: the VM restarts the stack that uses it. After a change to `.sops.yaml`,
`sops updatekeys secrets/ip-valet.yaml`.

| Secret | What |
| --- | --- |
| `borg-passphrase`, `borg-ssh-key` | The Borg repository's passphrase, and the SSH key of its Storage Box sub-account |
| `heartbeat-url` | The VM's healthchecks.io check: its ping URL |
| `pushover-token`, `pushover-user`, `pushover-e2ee-key` | Pushover's application token, your user key, and the end-to-end key in your Pushover apps |
| `cloudflare-dns-token` | Traefik's Cloudflare token, for the wildcard certificate |
| `authentik-env` | authentik's, as the lines of one file ([its README](stacks/authentik/README.md#secrets)) |
| `ipvalet-*` | ip-valet's ([its README](stacks/ip-valet/README.md#secrets)) |

## Rebuilding a VM

Bump its `generation` in `terraform/main.tf` and merge. The apply builds the
system, replaces the VM, installs NixOS from `main`, attaches the data disk, and
waits for the ingress to answer. The VM's sites are down from the replacement
until their stacks are up again. When the VMs were first installed, that took six
minutes for ip-valet and twenty for authentik: the install uses up the VM's burst
allowance, and Lightsail then slows its CPU while Docker still unpacks the
images. Until a stack is up, the ingress answers 404 for it.

The stacks come back from the data disk. Only the system disk's contents are
lost: Borg's cache, images, logs, and the SSH host key. Before a rebuild, take a
copy of the data disk, to delete once the VM has run well for a while:

```bash
aws lightsail create-disk-snapshot --disk-name authentik-data --disk-snapshot-name authentik-before-rebuild --region us-east-2
```

Afterwards:

- The VM has a new SSH host key: `ssh-keygen -R auth.holderhub.net`.
- `systemctl --failed` on the VM lists nothing.
- Its IPv6 address is new too (`ip -6 address`). If the VM's Cloudflare token is
  limited to its addresses, give it the new one, or Traefik cannot renew its
  certificate.
- The next backup reads everything again, so it takes longer.

**If the apply fails** after it replaced the VM, the data disk is safe: it is
attached only once NixOS is installed. Bump the `generation` again and merge to
start over.

## Restoring

`sudo borg-run list` shows the archives. To put back one stack's files, with
that stack stopped and its present files moved aside:

```bash
cd / && sudo borg-run extract ::<archive> srv/ip-valet
```

**After losing the data disk**, the new one is empty, and nothing here formats
a disk. This has not been rehearsed:

1. On the VM: `sudo mkfs.ext4 -L srv-data /dev/<the data disk>` (`lsblk` shows
   it: the one without partitions), then reboot.
2. The VM's key was on the lost disk, so it cannot read its secrets, nor its
   backups. Your workstation can: `sops decrypt --extract '["borg-passphrase"]'
   secrets/ip-valet.yaml`, and the same for `borg-ssh-key`. With them, extract
   `srv/secrets/age.key` from the last archive there, and put it on the VM.
3. On the VM: `sudo systemctl stop 'stack-*'`, `sudo systemctl restart
   sops-install-secrets`, then `cd / && sudo borg-run extract ::<archive> srv`,
   and reboot.

## Checking a change

In this directory:

```bash
nix build .#checks.x86_64-linux.{authentik,ip-valet}
```

```bash
nix build .#checks.x86_64-linux.{authentik,ip-valet}-stacks
```

```bash
nix build .#checks.x86_64-linux.vm-{authentik,ip-valet}
```

```bash
nix fmt -- $(git ls-files '*.nix')
```

The VM tests need KVM to run in minutes. A pull request that changes a stack also
starts the real images (`.github/workflows/stacks.yml`).
