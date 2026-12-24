# NixOS on the cloud VMs

The whole system of each VM that has moved from Debian and Ansible to NixOS,
as a flake. Terraform installs it once, when it creates the VM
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
| `stacks/` | The compose stacks: [`authentik`](stacks/authentik/README.md), [`ip-valet`](stacks/ip-valet/README.md), and the ingress (Traefik and CrowdSec) |
| `secrets/<vm>.yaml` | The VM's secrets, encrypted |
| `scripts/` | The nightly run, and the encrypted Pushover messages |
| `tests/` | Each VM's configuration in a VM: the first boots, the secrets, the nightly run, the alerts |
| `install.sh`, `start.sh` | What Terraform runs on a new VM |

| VM | State |
| --- | --- |
| ip-valet (`bytebandit`) | On NixOS |
| authentik | Written, not in use: Debian and Ansible still, until it is [moved](#moving-a-vm) |

The ingress and authentik are copies of infra-ansible's
`stacks/traefik-crowdsec` and `stacks/authentik`, which authentik's VM still
runs from there: until it moves, change both. The ingress's documentation is
still
[there](https://github.com/PatrickH298/infra-ansible/tree/main/stacks/traefik-crowdsec).

## How a VM runs

- **Deployments** (`modules/deploy.nix`): comin polls `main` every minute.
  It recreates only the containers whose configuration changed. A failed
  build or switch sends a Pushover, and the VM stays as it was.
- **The nightly run** (`modules/nightly.nix`), at 05:00 New York time: stops
  the stacks, backs up `/srv` with Borg, starts them again, and keeps the
  newest 30 archives. Then it reboots if a deployment brought a new kernel. If
  anything failed, it does not reboot, and sends a Pushover. authentik's is at
  04:30, so it is back up when ip-valet starts.
- **Updates**: Renovate proposes NixOS (`flake.lock`, weekly) and each image as
  pull requests. None merges itself.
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

## Moving a VM

From Debian and Ansible to NixOS, for authentik. ip-valet moved this way in
December 2026. Steps 1 to 4 change nothing that runs. **Step 5 takes the VM
down**, for about ten minutes if all goes well, and with it every sign-in that
goes through authentik; its data stays on the data disk throughout.

1. **CI must pass before a merge.** In this repository's settings, add `Build
   authentik` to the checks `main` requires. The VM takes whatever is merged.

2. **The VM's key**, made on your workstation and kept only on the data disk.
   This step and the next need age 1.3 or later (post-quantum keys), sops 3.13
   or later and ansible-vault, which a shell from this release of nixpkgs has:

   ```bash
   nix shell github:NixOS/nixpkgs/nixos-26.11#{age,sops,yq-go,jq,ansible}
   ```

   In it, make the key. This prints the public key, then `Saved on the VM`:

   ```bash
   key=$(age-keygen -pq) && ssh admin@auth.holderhub.net 'sudo sh -c "if [ -e /srv/secrets/age.key ]; then echo /srv/secrets/age.key is there already >&2; exit 1; fi; umask 077; cat > /srv/secrets/age.key"' <<<"$key" && echo Saved on the VM; unset key
   ```

   In [`.sops.yaml`](.sops.yaml), put it in place of `&authentik`'s
   `age1replace-me`.

3. **The secrets**, from infra-private's vault, in the same shell. No value is
   shown or written to a file. First the vault's key, in a file in memory; this
   asks for it, so paste it alone:

   ```bash
   read -rsp 'Vault key: ' k; (umask 077; printf '%s\n' "$k" > "$XDG_RUNTIME_DIR/vault-key"); unset k
   ```

   Then, with this repository and infra-private checked out in your home
   directory:

   ```bash
   cd ~/cloud-infra/nixos
   set -o pipefail
   vault() { ansible-vault view --vault-password-file "$XDG_RUNTIME_DIR/vault-key" ~/infra-private/inventory/"$1"/vault.yml | yq -o=json; }
   { vault group_vars/all && vault host_vars/authentik; } |
     jq --slurp 'add
       | with_entries(.key |= (ltrimstr("vault_") | gsub("_"; "-")))
       | {"borg-passphrase", "borg-ssh-key", "heartbeat-url",
          "pushover-token", "pushover-user", "pushover-e2ee-key",
          "cloudflare-dns-token", "authentik-env"}
       | with_entries(if .value == null then error("missing: " + .key) else .value |= tostring end)' |
     sops encrypt --filename-override secrets/authentik.yaml --input-type json --output-type yaml > secrets/new.yaml &&
     mv secrets/new.yaml secrets/authentik.yaml && echo Saved || rm -f secrets/new.yaml
   ```

   It ends with `Saved`. Look them over with `sops secrets/authentik.yaml`,
   delete the key's file (`rm "$XDG_RUNTIME_DIR/vault-key"`), then commit
   `.sops.yaml` and `secrets/authentik.yaml` in a pull request and merge it.

4. **A backup, and a copy of the disk.** On Pi, `infra-run daily authentik`,
   then on the VM `sudo borg-run list`, which must end with an archive from
   today. Then a snapshot of the data disk, to delete once the VM has run well
   for a while:

   ```bash
   aws lightsail create-disk-snapshot --disk-name authentik-data --disk-snapshot-name authentik-before-nixos --region us-east-2
   ```

5. **The move.** Remove `authentik` from infra-ansible's inventory first, or
   Pi's next run fails on it. Then a pull request here that sets `nixos = true`
   for `authentik` in `terraform/main.tf`. Its plan replaces the VM, the
   attachments of its disk and its address, and its firewall, and nothing of
   ip-valet's. It fails if step 2 or 3 is missing. Merge it, and watch the
   apply: it builds the system, replaces the VM, installs NixOS, attaches the
   disk, and waits for the ingress to answer.

6. **Check.** The VM has a new SSH host key (`ssh-keygen -R
   auth.holderhub.net`). Then:

   - `systemctl --failed` on the VM lists nothing;
   - <https://auth.holderhub.net> signs you in, and so does
     <https://bytebandit.holderhub.net> in a private window;
   - in authentik's admin interface, every outpost is healthy;
   - Traefik can still renew its certificate: if the Cloudflare token is
     limited to the VM's addresses, give it the new IPv6 address
     (`ip -6 address`), which changes with every rebuild;
   - `sudo systemctl start nightly` adds an archive to the old ones
     (`sudo borg-run list`). The first one reads everything again, so it takes
     longer;
   - healthchecks.io gets the heartbeat, and `sudo cloud-alert --title Test
     Hello` reaches your phone.

**To go back**, set `nixos = false` again and merge, put the VM back in
infra-ansible's inventory, and run `infra-run setup authentik` on Pi. The data
disk is the same for both.

**If the apply fails** after it replaced the VM, the data disk is safe: it is
attached only once NixOS is installed. Bump the VM's `generation` and merge to
start over, or go back.

Once a VM has settled, its stack, vault and host variables can leave
infra-ansible and infra-private.

## Rebuilding a VM

Bump its `generation` in `terraform/main.tf` and merge. The apply installs
`main` on a new VM, and the stacks come back from the data disk. Only its
system disk's contents are lost: Borg's cache, images, logs, and its SSH host
key.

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

The VM tests need KVM to run in minutes. A pull request that changes the ingress
or authentik also starts the real images (`.github/workflows/stacks.yml`).
