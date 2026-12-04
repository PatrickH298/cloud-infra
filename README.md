# cloud-infra

Terraform and host configuration for two Debian 13 VMs on Amazon Lightsail
(us-east-2): one runs [authentik](https://github.com/PatrickH298/authentik-server),
the other [ip-valet](https://github.com/PatrickH298/ipvalet-personal-deployment),
each behind the [Traefik + CrowdSec ingress](https://github.com/PatrickH298/traefik-crowdsec).

GitHub is the source of truth for everything: Terraform builds the VMs and
their DNS records from this repository, and each VM deploys its compose
stacks from their repositories' `main` branches by itself, within minutes of
a merge. Nothing is deployed by hand, and nothing on a VM needs to survive a
rebuild except its data disk.

**Moving to infra-ansible.** Ansible on Pi
([infra-ansible](https://github.com/PatrickH298/infra-ansible)) takes over the
VMs one at a time, replacing host-bootstrap, stack-sync and ssh-keys-sync
([Moving a VM to infra-ansible](#moving-a-vm-to-infra-ansible)). Terraform
stays here: the VMs, their disks, addresses, firewalls and DNS records. Until
a VM moves, everything below about stack-sync still describes it.

**This repository is public.** So is every Actions log, Terraform plans
included. No secret ever goes into code, variables, `user_data` or a log:
the only secrets on a VM are files on its data disk, put there once by hand
([First boot](#first-boot-of-a-vm)).

```
 GitHub                                                  AWS Lightsail, us-east-2
 ┌──────────────────────────┐  plan (PR) / apply (main) ┌────────────────────────────────────┐
 │ cloud-infra              │ ────────────────────────► │ authentik VM          ip-valet VM  │
 │  terraform/              │   + Cloudflare DNS        │  Debian 13, Docker    (same)       │
 │  hosts/<vm>/stacks.json  │ ◄──────────────────────── │  /srv: data disk                   │
 │  host/stack-sync.sh      │   every VM polls main:    │  stack-sync:                       │
 │  ssh/authorized_keys     │   stacks every 3 min,     │   ingress + authentik / ip-valet   │
 ├──────────────────────────┤   SSH keys every 10 min   │  unattended-upgrades, reboots      │
 │ traefik-crowdsec         │ ◄──────────────────────── │                                    │
 │ authentik-server         │                           └────────────────────────────────────┘
 │ ipvalet-personal-deploym.│
 └──────────────────────────┘
```

## Layout

| Path | What it is | A change here... |
| --- | --- | --- |
| `terraform/` | The VMs, their data disks, static IPv4 addresses, firewalls and Cloudflare records; the runner's records too ([The VMs](#the-vms)) | is applied when merged |
| `host/first-boot.sh` | First boot of a VM managed by infra-ansible: the users `admin` and `ansible` with their keys from ssh-pubkeys, nothing else | **rebuilds every VM with `first_boot = "infra-ansible"`** |
| `host/host-bootstrap.sh` | First-boot setup of a VM, run once by cloud-init ([How a VM works](#how-a-vm-works)) | **rebuilds every VM with `first_boot = "host-bootstrap"`** |
| `host/ssh-keys-sync.sh` | Installs `admin`'s SSH keys from `ssh/authorized_keys` | **rebuilds every VM with `first_boot = "host-bootstrap"`** |
| `host/stack-sync.sh` | Deploys a VM's compose stacks; runs from the VM's copy of this repository | applies on each VM within 3 minutes |
| `hosts/<vm>/stacks.json` | Which stacks a VM runs, and the files placed into their checkouts ([stack-sync](#stack-sync)) | applies within 3 minutes |
| `hosts/<vm>/ingress.env` | The ingress stack's `.env` on that VM | applies within 3 minutes |
| `ssh/authorized_keys` | Public keys that may log in as `admin`, on both VMs | applies within 10 minutes |
| `ci/` | Lint tool pins; the checks the plan runs: Lightsail IDs, and that a rebuilt VM gets its disk, static IP and firewall back | — |
| `.github/workflows/` | `terraform.yml` (plan on pull requests, apply on `main`), `ci.yml` (lint) | — |
| `bootstrap/` | Record of the one-time AWS account setup (IAM roles) | — |

## The VMs

| | authentik | ip-valet |
| --- | --- | --- |
| Lightsail bundle | `medium_3_0`: 2 vCPU, 4 GB, 80 GB, $24/month | `small_3_0`: 2 vCPU, 2 GB, 60 GB, $12/month |
| Data disk at `/srv` | 16 GB | 16 GB |
| Stacks (`hosts/<vm>/stacks.json`) | ingress, [authentik-server](https://github.com/PatrickH298/authentik-server) | ingress, [ipvalet-personal-deployment](https://github.com/PatrickH298/ipvalet-personal-deployment) |
| DNS | `auth` (A, AAAA) | `bytebandit`, `ipvalet-api` (A, AAAA), `ipv4-detect` (A), `ipv6-detect` (AAAA) |
| Reboot window (America/New_York) | 04:30 | 05:00 |

`auth` and `bytebandit` are [cut over](#cutover) from the old servers.
Everything is in `terraform/main.tf`.

`runner.holderhub.net` (A and AAAA, DNS only) points at infra-ansible's
runner, an OVH VPS for Forgejo's CI jobs (`external_hosts` in
`terraform/dns.tf`). Only its records are here: OVH owns the VM and its
addresses, and infra-ansible sets it up.

## How a VM works

### First boot: `host-bootstrap`

Terraform passes `host-bootstrap`, `ssh-keys-sync` and a few settings
(`/etc/host/host.conf`: role, time zone, reboot time, this repository) as the
instance's `user_data`, compressed into the single line Lightsail accepts.
cloud-init runs it once. It is safe to run again (`sudo host-bootstrap`):

1. **Data disk**: waits for Terraform to attach it, formats it only if it is
   blank (no signature of any kind, NVMe or Xen device of at least 8 GB),
   and mounts it at `/srv` by its label, `srv-data`. Docker's named volumes
   live on it too (`/srv/docker/volumes`, bind-mounted at
   `/var/lib/docker/volumes`), so the ingress keeps its certificates and
   CrowdSec its state across rebuilds. Docker requires both mounts: without
   the disk, nothing starts on empty state.
2. **System**: hostname, time zone (America/New_York), 2 GiB of swap.
3. **Packages**: a full upgrade; git, jq, tmux, unattended-upgrades.
4. **Docker Engine** from Docker's apt repository (key checked against its
   fingerprint), with `live-restore` and log rotation.
5. **Users**: `admin` (uid 1500, so no container's uid maps to it), with
   passwordless sudo and no password; every other login account the image
   brought is locked, expired and given `nologin`. Root's password is locked.
6. **sshd**: keys only, `admin` only, keys read only from the root-owned
   `/etc/ssh/authorized_keys/admin`; no root login; Lightsail's browser-SSH
   certificate authority removed (`TrustedUserCAKeys none`).
7. **Unattended upgrades**: every update (security, point releases,
   `-updates` and Docker's repository), unused packages and kernels removed,
   the package cache cleaned, and a reboot in the VM's window when an update
   needs one. Upgrades start at about 04:00.
8. **Timers**: `ssh-keys-sync`, and `stack-sync` through a small launcher
   that fetches this repository and runs `host/stack-sync.sh` from it.

`/var/log/host-bootstrap.log` has the whole run.

### What rebuilds a VM, and what does not

A changed `user_data` replaces the instance: Terraform stops it, detaches the
data disk, creates a new instance and attaches the disk to it, and the new VM
comes back with every stack and its state. The static IPv4 address stays; the
IPv6 address changes and the AAAA records follow in the same apply. Expect
about ten minutes of downtime for that VM.

Lightsail drops the disk attachment, the static IP attachment and the
firewall with the old instance. Terraform would not notice until a later
apply, so each is replaced with its instance (`replace_triggered_by` in
`terraform/lightsail.tf`). `ci/check-plan.sh` fails the plan, and the apply,
if a rebuild leaves one out. The static IP attachment and the firewall go
first: removing the disk attachment stops the instance, and Lightsail
refuses to change the ports of an instance that is stopping.

If an apply stops half-way, the next one finishes the rebuild: its plan
creates what the first one removed. Re-run the apply job on `main`.

| Rebuilds | Does not rebuild |
| --- | --- |
| `host/host-bootstrap.sh`, `host/ssh-keys-sync.sh` (both VMs) | `hosts/<vm>/*`, `host/stack-sync.sh`: read on each run |
| `first_boot`, `generation`, `reboot_time`, `bundle_id` of a VM; `blueprint_id`, `timezone` (both) | `ssh/authorized_keys`: read every 10 minutes |
| | `disk_size_gb` cannot change on an existing disk |

The plan shows `forces replacement` on `aws_lightsail_instance` when a merge
would rebuild a VM, and replaces that VM's disk and static IP attachments and
its public ports with it.

### stack-sync

Every 3 minutes (`stack-sync.timer`), the `stack-sync` command fetches this
repository's `main` and runs `host/stack-sync.sh` from it, which:

1. reads `hosts/<vm>/stacks.json` and checks it;
2. fetches each stack's repository at its `ref` (`main`) into
   `/var/lib/stack-sync/checkouts/<stack>`;
3. places the stack's host files into its checkout: its `.env` from
   `dotenv` (plus the host's `DOCKER_GID`), copies from this repository or
   from another stack's checkout, and links to files on the data disk;
4. runs `docker compose up --detach --wait --remove-orphans` in the
   checkout, in the order listed, when anything about the stack changed
   since its last successful deployment, or its containers are gone, or the
   last attempt failed;
5. once a day, removes images unused for a week.

A stack that fails is tried again on every run; one waiting for a secret
says so. `--wait` means a deployment only counts once every container is
healthy.

`stacks.json`, per stack:

| Key | Meaning |
| --- | --- |
| `name` | Checkout directory and the stack's name in `stack-sync status`. Compose takes the project name from the compose file's `name:` |
| `repo`, `ref` | `https://github.com/<owner>/<repo>` and the branch (or tag) to follow |
| `wait_timeout` | Seconds `docker compose up --wait` may take (30–3600, default 600) |
| `dotenv` | A file in this repository written as the checkout's `.env`, after `DOCKER_GID=<the host's docker group>` |
| `files[]` | `{"path": "<in the checkout>", "copy": "config:<path in this repository>"}`, `"copy": "stack:<stack>:<path in its checkout>"`, or `"link": "/srv/<path>"` (a symlink; the stack waits until the target exists) |

The ingress on the ip-valet VM is the example of all three: its `.env`
comes from `hosts/ip-valet/ingress.env`, its `compose.override.yaml` (the
networks Traefik shares with ip-valet's services) from
ipvalet-personal-deployment's checkout, and its Cloudflare token is a link to
`/srv/secrets/ingress/cf_dns_api_token`. CI checks every `stacks.json` with
`stack-sync validate`.

Merging to `main` in any of the stack repositories deploys within about
3 minutes; so does a change to `hosts/`. Removing a stack from
`stacks.json` does not stop it: run `docker compose down` in its checkout.

## Setting up

The AWS account, the state bucket, the OIDC roles and the repository settings
are as described in the setup document (Personal Cloud Infrastructure). Then:

1. **Repository variables** (Settings → Secrets and variables → Actions →
   Variables), none secret:

   | Name | Value |
   | --- | --- |
   | `AWS_REGION` | `us-east-2` |
   | `AWS_PLAN_ROLE_ARN`, `AWS_APPLY_ROLE_ARN` | the two roles' ARNs |
   | `TF_STATE_BUCKET` | `tfstate-<ACCOUNT_ID>-us-east-2` |
   | `CLOUDFLARE_ZONE_ID` | holderhub.net's zone ID (the zone's Overview page) |

   and the secrets `CLOUDFLARE_API_TOKEN_READ` (repository) and
   `CLOUDFLARE_API_TOKEN` (environment `production`).
2. **Your SSH public key** in `ssh/authorized_keys`. Terraform refuses to
   create a VM without one.
3. **The provider lock file**, so CI and your machine use the same provider
   builds. Locally, from the repository root:

   ```bash
   terraform -chdir=terraform init -backend=false
   ```

   ```bash
   terraform -chdir=terraform providers lock -platform=linux_amd64 -platform=darwin_arm64 -platform=darwin_amd64
   ```

   and commit `terraform/.terraform.lock.hcl`. Renovate keeps it current.
4. **Required status checks** on `main` once both workflows have run once:
   `plan` and `Lint`.

The first merge to `main` then creates both VMs. Running Terraform locally
works too, with the `personal` AWS profile and a Cloudflare token:

```bash
terraform -chdir=terraform init -backend-config="bucket=tfstate-<ACCOUNT_ID>-us-east-2"
```

```bash
AWS_PROFILE=personal TF_VAR_cloudflare_zone_id=<zone ID> CLOUDFLARE_API_TOKEN=<token> terraform -chdir=terraform plan
```

## First boot of a VM

After the apply that creates a VM, once per data disk (a rebuild keeps all of
this). The apply's output has the address.

1. **Wait for the bootstrap**, about five minutes after the apply (it may
   reboot once for a new kernel). Until it has installed the keys from
   `ssh/authorized_keys`, SSH refuses every key:

   ```bash
   ssh admin@<VM IPv4>
   ```

   ```bash
   cloud-init status --wait && sudo tail -n 20 /var/log/host-bootstrap.log
   ```

2. **The ingress's Cloudflare token**, one per VM. In Cloudflare: My Profile
   → API Tokens → Create Custom Token, permissions *Zone / Zone / Read* and
   *Zone / DNS / Edit*, zone resources *holderhub.net* only, no IP filter
   (Lightsail has no static IPv6, so a filter would break on every rebuild).
   Name it after the VM. Then on the VM (`read -s` keeps it out of the
   history and off the screen):

   ```bash
   sudo install -d -m 0700 /srv/secrets/ingress
   ```

   ```bash
   read -rsp 'Token: ' T; echo; printf '%s' "$T" | sudo install -o 65532 -g 65532 -m 0400 /dev/stdin /srv/secrets/ingress/cf_dns_api_token; unset T
   ```

3. **The application's secrets**:
   - authentik VM: `/srv/secrets/authentik.env`, as in authentik-server's
     README: *Secrets* for a new install, or *Importing an existing
     authentik* to bring the old one over (the plan for the cutover).
   - ip-valet VM: ipvalet-personal-deployment's README, *First deploy*:
     the rules file and the secrets under `/srv/secrets/ip-valet`.

4. **Check** within 3 minutes:

   ```bash
   sudo stack-sync status
   ```

   Every stack `ok`. While one says `waiting` or `failed`, the log says why:
   `journalctl -u stack-sync.service -n 50`.

### ip-valet's client CA

ip-valet's API accepts only clients with a certificate from ip-valet's CA
(ipvalet-personal-deployment README, *Client certificates*). The CA's
certificate is public and lives here, as
`hosts/ip-valet/ipvalet-client-ca.pem` (`CN = ip-valet client CA`, valid
until November 2046); its key never leaves your machine. stack-sync copies it
into the ingress as `traefik/client-ca/ipvalet.pem`, and
`MTLS_CLIENT_CAS=ipvalet` in `hosts/ip-valet/ingress.env` gives the API's
router its client-certificate TLS option.

Check that the endpoint asks for this CA:

```bash
openssl s_client -connect ipvalet-api.holderhub.net:443 -servername ipvalet-api.holderhub.net </dev/null 2>/dev/null | grep -A1 "Acceptable client certificate CA names"
```

To rotate the CA, put both certificates in the file, move the clients over,
then remove the old one; `docker restart ingress-traefik-1` on the VM after
each change (Traefik reads CA files only when its TLS configuration loads).

## Cutover

A name marked `cutover = true` in `terraform/main.tf` keeps pointing at its
old server until it is listed in `dns_cutover` there. `auth` and
`bytebandit` are cut over. Each name moves on its own. Before the pull
request that adds a name:

1. Its VM built and healthy: for `auth`, authentik imported
   (authentik-server README, *Importing an existing authentik*); for
   `bytebandit`, ip-valet's secrets in place.
2. Tested without DNS, from your machine (the wildcard certificate works
   before DNS moves):

   ```bash
   curl --resolve auth.holderhub.net:443:<authentik VM IPv4> https://auth.holderhub.net/-/health/ready/
   ```

Then, with downtime from step 2 to the end of the apply:

1. Open the pull request adding the name to `dns_cutover`. Its plan fails
   while the old A and AAAA records for that name exist: Cloudflare would
   serve the old and new addresses side by side.
2. Delete those records in Cloudflare. The site is down from here.
3. Re-run the pull request's `plan` job: it now creates the two records.
   Merge; the apply creates them within a minute or two.
4. Stop the old servers once the new ones are confirmed, and keep their data
   until you are satisfied.

## Moving a VM to infra-ansible

Each VM moves on its own, authentik first: bytebandit's sign-in goes through
it. Moving rebuilds the VM from its data disk: the stacks come back with the
same Compose project names (`ingress`, `authentik`, `ip-valet`), so they find
their volumes and their data under `/srv`. infra-ansible calls the ip-valet VM
`bytebandit`.

Before the first VM moves, once:

- **Pi runs infra-ansible**, and Pi's key is in ssh-pubkeys as
  `automation/pi-ansible.pub` (infra-ansible's README, "Setting up Pi").
  `host/first-boot.sh` installs the keys at first boot and changes nothing
  while `automation/` is empty: the VM would stay unreachable for Ansible.

Then, for each VM:

1. **Its vault entries**, every one its template in infra-private lists
   (`inventory/host_vars/<vm>/vault.yml.example`: heartbeat, Borg,
   Cloudflare, the application). Copy the application secrets exactly from
   the files under `/srv/secrets` on the VM today: authentik's
   `authentik.env`; ip-valet's database password, API key, OIDC client secret
   and outpost token; the ingress's Cloudflare token on both. infra-ansible
   writes them back to the same paths.
2. **A pull request setting `first_boot = "infra-ansible"`** for the VM in
   `terraform/main.tf`. Its plan replaces that VM's instance, its disk and
   static IP attachments and its public ports, updates its AAAA records, and
   changes nothing else. Merge it when you can run the next step right away:
   the apply rebuilds the VM, which comes up with users and keys only, no
   Docker and no stacks.
3. **On Pi**, once the apply has finished:

   ```bash
   infra-run setup authentik
   ```

   It accepts the VM's new host key, mounts the data disk, installs Docker,
   applies every update and starts the stacks, waiting until each is healthy.
4. **Check** the service, for authentik:

   ```bash
   curl -fsS -o /dev/null -w '%{http_code}\n' https://auth.holderhub.net/-/health/ready/
   ```

   For the ip-valet VM: `infra-run setup bytebandit`, then
   `https://bytebandit.holderhub.net` and the client-certificate check in
   [ip-valet's client CA](#ip-valets-client-ca).

From then on, Pi's daily run maintains the VM: updates and reboots, Borg
backups of `/srv` with the apps stopped, and the stacks from their
repositories. A rebuilt VM (a new `generation`, `bundle_id` or
`blueprint_id`) comes back with users only: run `infra-run setup <vm>` after
every apply that replaces one.

When both have moved, the host-bootstrap side goes: `host/host-bootstrap.sh`,
`host/ssh-keys-sync.sh`, `host/stack-sync.sh`, `hosts/`, `ssh/`, the
`first_boot` switch and the sections above that describe them, and the
stack-sync passages in authentik-server's and ipvalet-personal-deployment's
READMEs.

## Day to day

On a VM, as `admin`:

| | |
| --- | --- |
| `sudo stack-sync status` | Each stack's fetched and deployed commit, and the last result |
| `sudo stack-sync run` | Deploy now instead of within 3 minutes (`--force` redeploys every stack) |
| `sudo stack-sync pause <reason>` / `resume` | Stop deploying, for example during a restore. Survives reboots; running containers are not touched. The application READMEs' import and restore procedures use it |
| `journalctl -u stack-sync.service` | What stack-sync did, and compose's output |
| `journalctl -u ssh-keys-sync.service` | Key changes, with fingerprints |
| `journalctl -u apt-daily-upgrade` and `/var/log/unattended-upgrades/` | What was upgraded, and when |
| `cat /var/run/reboot-required.pkgs` | What is waiting for tonight's reboot |

Stack checkouts are in `/var/lib/stack-sync/checkouts/<stack>`; `docker
compose` commands work there (`sudo -i`, then `cd` and `docker compose ps`).
Changes there are overwritten: change the repositories instead.

**SSH keys:** edit `ssh/authorized_keys` and merge. A version with no keys,
or with a line that is not a valid key, is refused and the VMs keep the keys
they have.

**Rebuilding a VM:** bump its `generation` in `terraform/main.tf` and merge.
The same happens on its own when a host script changes. Debian's next major
release is a rebuild too: change `blueprint_id`. A VM moved to infra-ansible
comes back with users only: run `infra-run setup <vm>` on Pi after the apply.

**Removing a VM** fails the plan on purpose (`prevent_destroy` on its disk):
remove the protection in its own pull request first, knowing the disk and
everything on it will be deleted.

## Security notes

- Merging to `main` here, or in any stack repository, is root on the VMs:
  stack-sync deploys whatever the compose files say, and Docker is root.
  `main` is protected everywhere; keep it that way.
- Plans run only for branches of this repository, never forks, with a role
  that can read Lightsail and the state but change nothing (and cannot fetch
  SSH access details). Only `main`, through the `production` environment, can
  apply.
- The VMs hold no AWS credentials; Lightsail has no instance roles. Their
  secrets are the files under `/srv/secrets`, readable by root alone. Keep
  copies in your password manager: backups (not set up yet) will not hold
  them.
- SSH is open to the internet, keys only and `admin` only. Lightsail's
  browser SSH is off, and Lightsail's default key is never read.

## Costs

| Item | USD/month |
| --- | --- |
| Lightsail Medium, 4 GB (authentik) | 24.00 |
| Lightsail Small, 2 GB (ip-valet) | 12.00 |
| Two 16 GB data disks at $0.10/GB | 3.20 |
| S3 state bucket | < 0.10 |
| **Total** | **about 39.30** |

## Not done yet

- Backups: borgmatic, from its own compose repository, as a third stack on
  each VM; a dead man's switch for it.
- `bootstrap/`: the IAM JSON files from `~/aws-bootstrap`.
