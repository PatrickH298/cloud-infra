# NixOS on the cloud VMs

The whole system of each VM, as a flake. Terraform installs it once, when it creates the VM
([`terraform/nixos.tf`](../terraform/nixos.tf); the one at OVH is
[installed by hand](#the-vm-at-ovh)); after that the VM keeps itself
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
| `stacks/` | The compose stacks: [`authentik`](stacks/authentik/README.md), [`ip-valet`](stacks/ip-valet/README.md), [`netbird`](stacks/netbird/README.md), and the ingress (Traefik and CrowdSec) |
| `secrets/<vm>*.yaml` | The VM's secrets, encrypted |
| `scripts/` | The nightly run, and the encrypted Pushover messages |
| `tests/` | Each VM's configuration in a VM: the first boots, the secrets, the nightly run, the alerts. And the ingress with its real images |
| `install.sh`, `start.sh` | What Terraform runs on a new VM |

The VMs are ip-valet (it calls itself `bytebandit`), authentik and netbird.
The first two ran Debian until December 2026, managed by Ansible. The fourth,
netbird-relay, is at OVH, and has no data disk, no stacks and no backup
([The VM at OVH](#the-vm-at-ovh)).

## How a VM runs

- **Deployments** (`modules/deploy.nix`): comin polls `main` every minute.
  It recreates only the containers whose configuration changed. A failed
  build or switch sends a Pushover, and the VM stays as it was.
- **The nightly run** (`modules/nightly.nix`), at 05:00 New York time: stops
  the stacks, backs up `/srv` with Borg, starts them again, and keeps the
  newest 30 archives. Then it reboots if a deployment brought a new kernel. If
  anything failed, it does not reboot, and sends a Pushover. authentik's is at
  04:30, so it is back up when ip-valet starts, and NetBird's at 05:30.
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
- **Logs and metrics** (`modules/monitoring.nix`) go to Nexus
  ([below](#logs-and-metrics)), but for ip-valet's, which shuts down in January 2027.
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

GitHub cannot show what changed in a secret. Git on your workstation can, once told
how:

```bash
git config diff.sops.textconv "nix shell nixpkgs#sops -c sops decrypt"
```

| Secret | What |
| --- | --- |
| `borg-passphrase`, `borg-ssh-key` | The Borg repository's passphrase, and the SSH key of its Storage Box sub-account |
| `heartbeat-url` | The VM's healthchecks.io check: its ping URL |
| `pushover-token`, `pushover-user`, `pushover-e2ee-key` | Pushover's application token, your user key, and the end-to-end key in your Pushover apps |
| `cloudflare-dns-token` | Traefik's Cloudflare token, for the wildcard certificate |
| `authentik-env` | authentik's, as the lines of one file ([its README](stacks/authentik/README.md#secrets)) |
| `netbird-*` | NetBird's, in a file of their own, `secrets/netbird-server.yaml` ([its README](stacks/netbird/README.md#secrets)) |
| `netbird-relay-auth-secret` | What the relay knows NetBird's devices by, shared with NetBird's server: `secrets/netbird-relay-auth.yaml`, which both VMs can read |
| `ingest-url`, `ingest-hosts`, `ingest-password` | Where the VM sends its logs and metrics, and its password there, in a file of their own, `secrets/<vm>-monitoring.yaml` ([Logs and metrics](#logs-and-metrics)) |
| `ipvalet-*` | ip-valet's ([its README](stacks/ip-valet/README.md#secrets)) |

## Logs and metrics

authentik, netbird and netbird-relay send their journal, their containers' lines
included, and their metrics to Nexus, which keeps them and shows them in Grafana,
where each is under **Host**
([`modules/monitoring.nix`](modules/monitoring.nix)). Nexus's repository says how
long it keeps them and who can read them.

They go over NetBird, encrypted, with a password for each VM that can add and not
read. Nothing comes in that way: the VM drops whatever NetBird brings it but
answers, whatever the policies say ([`modules/netbird.nix`](modules/netbird.nix)).

A VM needs none of this. While Nexus does not answer, what waits is kept on the
VM's disk, up to 1 GB each for logs and metrics, and sent later. The journal stays
on the VM too, 2 GB at most with Docker, so `journalctl` and `docker logs` work as
ever.

**Joining NetBird,** once for each VM, and again after a rebuild or a reinstall: the
membership is in `/var/lib/netbird`, on the system disk. In NetBird's dashboard:

1. **Settings → Setup Keys → Create Key:** good for a day, for as many uses as there
   are VMs to join, with the auto-assigned group `cloud` (type the name to make
   it). After a rebuild, delete the VM's old entry under **Peers** first.
2. Give each VM the key. The command asks for it, so it stays out of the shell's
   history:

   ```bash
   ssh -t admin@auth.holderhub.net 'read -rsp "Key: " key && echo && sudo NB_SETUP_KEY="$key" netbird up'
   ```

   ```bash
   ssh -t admin@netbird.holderhub.net 'read -rsp "Key: " key && echo && sudo NB_SETUP_KEY="$key" netbird up'
   ```

   ```bash
   ssh -t admin@netbird-relay.holderhub.net 'read -rsp "Key: " key && echo && sudo NB_SETUP_KEY="$key" netbird up'
   ```

3. **Access Control → Policies:** TCP 443 from `cloud` to `nexus`, in that direction
   alone. Nexus's README has the line its description needs, which opens the one
   service that takes them in.

To see whether they arrive, on a VM. It prints nothing once they do:

```bash
sudo journalctl -u vlagent -u vmagent --since -10min | grep -iE 'warn|error'
```

To change a VM's password: `secrets/<vm>-monitoring.yaml` here, and the same one in
Nexus's repository.

## A new VM

Its key, its secrets and its place for backups come first, in the pull request
that adds it to `terraform/main.tf`: the plan fails until its secrets are
encrypted to its key. On your workstation, in this directory, for a VM called
`netbird`:

1. **Its key.** Keep the file until step 6. The second command prints the public
   half, which replaces `age1replace-me` in `.sops.yaml`:

   ```bash
   nix shell nixpkgs#age -c age-keygen -pq -o ~/netbird-age.key
   ```

   ```bash
   nix shell nixpkgs#age -c age-keygen -y ~/netbird-age.key
   ```

2. **Its backups.** In Hetzner's console, a new sub-account of the Storage Box
   with its own directory, SSH and external reachability. Its number goes where
   `hosts/netbird/default.nix` says `subN`. Then an SSH key for it, which
   the last command installs with the sub-account's password:

   ```bash
   ssh-keygen -t ed25519 -N "" -C netbird -f ~/netbird-borg
   ```

   ```bash
   ssh-copy-id -p 23 -s -i ~/netbird-borg.pub u651803-subN@u651803-subN.your-storagebox.de
   ```

3. **Its heartbeat.** A new check in healthchecks.io, with a period of 5 minutes.
4. **Its secrets.** The first command opens them in your editor, to replace every
   `replace-me` ([Secrets](#secrets) says what each is; `borg-ssh-key` is
   `~/netbird-borg`, the whole file; a long new passphrase, which your password
   manager keeps too; Pushover's three are the same as in `authentik.yaml`). The
   second encrypts them to the VM's key as well:

   ```bash
   nix shell nixpkgs#sops -c sops secrets/netbird.yaml
   ```

   ```bash
   nix shell nixpkgs#sops -c sops updatekeys secrets/netbird.yaml
   ```

5. **Merge**, once every check has passed. The apply creates the VM, installs it,
   and then waits 20 minutes for it to answer, which it does only after step 6.
6. **Its data disk**, once the apply's log says `waiting for netbird to
   answer`. Nothing here ever formats a disk, so this is by hand. `lsblk` shows
   which one it is: the 8 GB one, without partitions. If that is not
   `nvme1n1`, change the second command.

   ```bash
   ssh admin@netbird.holderhub.net lsblk
   ```

   ```bash
   ssh -t admin@netbird.holderhub.net sudo mkfs.ext4 -L srv-data /dev/nvme1n1
   ```

   ```bash
   ssh admin@netbird.holderhub.net 'sudo udevadm settle && { mountpoint -q /srv || sudo mount /srv; } && sudo install -d -m 0700 /srv/secrets && sudo install -m 0400 /dev/stdin /srv/secrets/age.key' < ~/netbird-age.key
   ```

   ```bash
   ssh admin@netbird.holderhub.net sudo reboot
   ```

   If the 20 minutes ran out first, re-run the apply job.
7. **Its first backup.** `borg-run init` makes the repository. The key it
   exports belongs in your password manager, with the passphrase:

   ```bash
   ssh -t admin@netbird.holderhub.net 'sudo borg-run init --encryption repokey-blake2 && sudo borg-run key export && sudo systemctl start nightly && systemctl --failed'
   ```

Then delete `~/netbird-age.key` and `~/netbird-borg`: the VM has both, and
the first is in its backups. `Build <vm>` joins the checks that `main` requires.

## The VM at OVH

netbird-relay is a VPS at OVH that runs NetBird's relay, and nothing else
([`hosts/netbird-relay/relay.nix`](hosts/netbird-relay/relay.nix)). Where two
devices find no direct way to each other, their traffic goes through it, on
port 443 (TCP and UDP). It cannot read it: the devices encrypt it for each
other.

It deploys `main`, updates and sends alerts like the others. What differs:

- **Terraform has only its DNS records.** It is installed by hand, below.
- **It has one disk**, so `/srv` is a directory on it, and an install erases
  everything.
- **It has no backup.** Its key and its certificate are all it keeps. The key is
  replaced by an install, and the certificate comes back by itself.
  `cloud.nightly.repo = null` leaves the nightly run only the reboot for a new
  kernel, at 06:00.
- **It runs the QEMU guest agent**, which OVH uses to take a consistent snapshot
  or automated backup of a running VM. `systemctl status qemu-guest-agent` shows
  it running. The VMs on Lightsail have none: AWS does not use it.
- **A health check** every 15 minutes calls the relay at its public name, and
  sends an alert if it does not answer or its certificate has run out.

If it does not come up, OVH's control panel has a KVM console, where the boot
menu offers the earlier systems, and a rescue mode.

### Installing it

On your workstation, in this directory. The first three steps go into `main`
before the install, because the VM deploys `main` within a minute of its first
start.

1. **Its key.** The second command prints the public half, which replaces
   `age1replace-me` (or, at a later install, the old key) in `.sops.yaml`:

   ```bash
   nix shell nixpkgs#age -c age-keygen -pq -o ~/netbird-relay-age.key
   ```

   ```bash
   nix shell nixpkgs#age -c age-keygen -y ~/netbird-relay-age.key
   ```

2. **Its secrets.** Make a check in healthchecks.io, with a period of 5 minutes.
   The first command opens the secrets, to replace every `replace-me`
   (Pushover's three are the same as in `authentik.yaml`). The other two encrypt
   both files to the VM's key as well. The second file is the one that NetBird's
   server reads too:

   ```bash
   nix shell nixpkgs#sops -c sops secrets/netbird-relay.yaml
   ```

   ```bash
   nix shell nixpkgs#sops -c sops updatekeys secrets/netbird-relay.yaml
   ```

   ```bash
   nix shell nixpkgs#sops -c sops updatekeys secrets/netbird-relay-auth.yaml
   ```

3. **Merge** that, once every check has passed, and bring your checkout to
   `main`: the install takes the system from it.

4. **Prepare Debian.** The installer logs in with a key of its own, and takes
   over the keys in `admin`'s home. The Debian that Ansible set up reads keys
   from `/etc/ssh` alone and has none there. This changes both, and installs
   `cpio`, which the installer needs. Its last line must name both places:

   ```bash
   ssh admin@135.148.138.62 'set -e
   install -d -m 700 ~/.ssh
   install -m 600 /etc/ssh/authorized_keys/admin ~/.ssh/authorized_keys
   echo "AuthorizedKeysFile /etc/ssh/authorized_keys/%u .ssh/authorized_keys" | sudo tee /etc/ssh/sshd_config.d/00-a.conf >/dev/null
   sudo sshd -t
   sudo systemctl reload ssh
   sudo apt-get -q update
   sudo apt-get -qy install cpio
   sudo sshd -T -C user=admin,host=x,addr=192.0.2.1 | grep -i authorizedkeysfile'
   ```

   On a Debian fresh from OVH's control panel, only `cpio` may be missing, and
   the login is `debian`.

5. **Start the installer**, in the VM's memory. The disk stays as it is, and a
   reboot from OVH's control panel brings Debian back:

   ```bash
   nix run .#nixos-anywhere -- --flake .#netbird-relay --phases kexec --target-host admin@135.148.138.62
   ```

   Then check that the installer has the disk that
   [`modules/ovh.nix`](modules/ovh.nix) names, 40 GB, and an IPv4 default route:

   ```bash
   ssh root@135.148.138.62 'lsblk -d; ls -l /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi0-0-0-0; ip route show default'
   ```

6. **Install. This erases the disk.** The first command lays out the key's place
   on it:

   ```bash
   keys=$(mktemp -d) && install -d -m 755 "$keys/srv" && install -d -m 700 "$keys/srv/secrets" && install -m 400 ~/netbird-relay-age.key "$keys/srv/secrets/age.key"
   ```

   ```bash
   nix run .#nixos-anywhere -- --flake .#netbird-relay --phases disko,install,reboot --extra-files "$keys" --target-host root@135.148.138.62
   ```

7. **Check it**, a few minutes later. The first command forgets Debian's host
   key. The health check answers `"status":"healthy"`, the test alert arrives,
   the ping over IPv6 is answered, and nothing has failed:

   ```bash
   ssh-keygen -R 135.148.138.62
   ```

   ```bash
   ssh admin@netbird-relay.holderhub.net 'curl -sS http://127.0.0.1:9000/health; sudo cloud-alert --title Test "Hello from netbird-relay"; sudo comin status; ping -6 -c 1 one.one.one.one; systemctl --failed'
   ```

Then delete `~/netbird-relay-age.key` and `$keys`: a new install makes a new key.

## Rebuilding a VM

Bump its `generation` in `terraform/main.tf` and merge. The apply builds the
system, replaces the VM, installs NixOS from `main`, attaches the data disk, and
waits for port 80 to answer. The VM's sites are down from the replacement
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
- It is no longer in NetBird: [join it again](#logs-and-metrics), if it sends logs
  and metrics.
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
nix build .#checks.x86_64-linux.{authentik,ip-valet,netbird,netbird-relay}
```

```bash
nix build .#checks.x86_64-linux.{authentik,ip-valet,netbird}-stacks
```

```bash
nix build .#checks.x86_64-linux.vm-{authentik,ip-valet,netbird,netbird-relay}
```

```bash
nix fmt -- $(git ls-files '*.nix')
```

The VM tests need KVM to run in minutes. A pull request that changes a stack also
starts the real images (`.github/workflows/stacks.yml`).
