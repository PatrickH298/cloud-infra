# cloud-infra

Terraform for two VMs on Amazon Lightsail (us-east-2): one runs
[authentik](https://github.com/PatrickH298/infra-ansible/tree/main/stacks/authentik), the other
[ip-valet](nixos/stacks/ip-valet/README.md), each
behind the [Traefik + CrowdSec ingress](https://github.com/PatrickH298/infra-ansible/tree/main/stacks/traefik-crowdsec).

Terraform builds the VMs, their data disks, static IPv4 addresses, firewalls
and Cloudflare records from this repository. Nothing on a VM needs to survive
a rebuild except its data disk. What runs on each comes from one of two
places:

- **ip-valet runs NixOS.** Its whole system is in [`nixos/`](nixos/README.md)
  here: Terraform installs it, and the VM then follows `main` by itself.
- **authentik runs Debian 13**, and everything on it is
  [infra-ansible](https://github.com/PatrickH298/infra-ansible)'s, run from Pi:
  users and SSH, Docker, updates and reboots, Borg backups of `/srv`, and the
  stacks, which live in its `stacks/` directory. Its NixOS system is ready in
  `nixos/`, and not in use until it is
  [moved](nixos/README.md#moving-a-vm).

What this README says about infra-ansible, Pi and first boot is for a VM with
`nixos = false` in `terraform/main.tf`: authentik.

Until December 2026, each VM set itself up (host-bootstrap) and deployed its
own stacks (stack-sync). Both moved to infra-ansible; Git history has the old
system.

**This repository is public.** So is every Actions log, Terraform plans
included. No secret ever goes into code, variables, `user_data` or a log.
authentik's secrets are in infra-private's vault, and infra-ansible writes them
to `/srv/secrets` on the data disk. ip-valet's are in `nixos/secrets/`, which
sops encrypts ([Secrets](nixos/README.md#secrets)).

```
 GitHub                                      AWS Lightsail, us-east-2
 ┌─────────────────────┐ plan (PR)           ┌──────────────────────────────────┐
 │ cloud-infra         │ apply (main)        │ authentik VM     ip-valet VM     │
 │  terraform/         │ ──────────────────► │  Debian 13       NixOS           │
 │  host/first-boot.sh │ + Cloudflare DNS    │                  (bytebandit)    │
 │  nixos/             │ ◄────────────────── │  /srv: data disk                 │
 └─────────────────────┘                     │  ingress + authentik / ip-valet  │
                                             └──────────────────────────────────┘
 Pi, at home             (ip-valet polls main)  ▲
 ┌─────────────────────┐ SSH as ansible: setup, │
 │ infra-ansible       │ daily run ─────────────┘
 │ infra-private       │ stacks from infra-ansible's stacks/
 └─────────────────────┘
```

## Layout

| Path | What it is | A change here... |
| --- | --- | --- |
| `terraform/` | The VMs, their data disks, static IPv4 addresses, firewalls and Cloudflare records ([The VMs](#the-vms)) | is applied when merged |
| `host/first-boot.sh` | First boot of a VM: the users `admin` and `ansible` with their keys from ssh-pubkeys, nothing else ([First boot](#first-boot)) | **rebuilds every Debian VM** |
| `nixos/` | The NixOS VMs: their systems, stacks and encrypted secrets ([its README](nixos/README.md)) | **is deployed by every NixOS VM** a minute after a merge |
| `ci/` | Lint tool pins; the checks the plan runs: Lightsail IDs, and that a rebuilt VM gets its disk, static IP and firewall back; Nix for the workflows | — |
| `.github/workflows/` | `terraform.yml` (plan on pull requests, apply on `main`), `nixos.yml` (builds and tests the NixOS VMs' systems), `stacks.yml` (starts authentik's real images when they change), `ci.yml` (lint) | — |
| `bootstrap/` | Record of the one-time AWS account setup (IAM roles) | — |

## The VMs

| | authentik | ip-valet |
| --- | --- | --- |
| System | Debian 13, by infra-ansible | NixOS, from [`nixos/`](nixos/README.md) |
| Host name | `authentik` | `bytebandit` |
| Lightsail bundle | `medium_3_0`: 2 vCPU, 4 GB, 80 GB, $24/month | `small_3_0`: 2 vCPU, 2 GB, 60 GB, $12/month |
| Data disk at `/srv` | 16 GB | 16 GB |
| Stacks | ingress, [authentik](https://github.com/PatrickH298/infra-ansible/tree/main/stacks/authentik) | ingress, [ip-valet](nixos/stacks/ip-valet/README.md) |
| DNS | `auth` (A, AAAA) | `bytebandit`, `ipvalet-api` (A, AAAA), `ipv4-detect` (A), `ipv6-detect` (AAAA) |

`auth` and `bytebandit` are [cut over](#cutover) from the old servers.
Everything is in `terraform/main.tf`. The ip-valet VM keeps its name here:
Lightsail names the VM, its disk and its address after it, so renaming it
would replace all three.

ip-valet's API accepts only clients with a certificate from ip-valet's CA.
The CA's certificate, and the ingress setting that requires it, are in
`nixos/hosts/ip-valet/` (`client-ca.pem`, and `MTLS_CLIENT_CAS` in
`stacks.nix`).

## How a VM is set up

This is for a Debian VM. A NixOS one is set up by the apply that creates it
([nixos/README.md](nixos/README.md)).

### First boot

Terraform passes `host/first-boot.sh` as the instance's `user_data`,
compressed into the single line Lightsail accepts. cloud-init runs it once.
It creates two users, with no password and passwordless sudo:

- `admin` (uid 1500), with the keys in ssh-pubkeys' `current-workstations/`.
  Debian's image creates it as uid 1000, which is authentik's: it moves to
  1500, so no container's uid maps to an account with sudo.
- `ansible` (uid 1501), with Pi's key from `automation/`.

sshd then accepts keys only, for those two users only, and ignores
Lightsail's default key and browser-SSH certificate authority. Nothing else
is set up: no Docker, no stacks.

It reads and checks every key before it changes anything. If ssh-pubkeys is
unreachable or a folder has no key, the VM stays as Lightsail made it, and
`/var/log/first-boot.log` says why.

### Setup from Pi

After an apply that creates or rebuilds a VM, on Pi:

```bash
infra-run setup authentik
```

It accepts the VM's new host key, mounts the data disk
(formatting it only if blank), installs Docker, applies every update and
starts the stacks, waiting until each is healthy (infra-ansible's README, "A
new or rebuilt cloud VM"). The VM's services are down from the apply until
then: merge a rebuild only when you can run it right away.

A new VM, with a new data disk, needs its entries in infra-private's vault
first: its template there lists them
(`inventory/host_vars/<name>/vault.yml.example`).

From then on, Pi's daily run maintains the VM: updates and reboots, Borg
backups of `/srv` with the apps stopped, and the stacks from their
repositories.

### What rebuilds a VM, and what does not

A changed `user_data` replaces the instance: Terraform stops it, detaches the
data disk, creates a new instance and attaches the disk to it. The static
IPv4 address stays; the IPv6 address changes and the AAAA records follow in
the same apply. Then run the setup from Pi (a NixOS VM needs none): the stacks
come back from the data disk with their state.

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
| `host/first-boot.sh` (authentik) | Keys in ssh-pubkeys: read at first boot, then kept by infra-ansible or `nixos/` |
| `generation`, `bundle_id`, `nixos` of a VM; `blueprint_id` (both) | Stacks, settings and secrets: infra-ansible's, and for ip-valet `nixos/` |
| | `disk_size_gb` cannot change on an existing disk |

The plan shows `forces replacement` on `aws_lightsail_instance` when a merge
would rebuild a VM, and replaces that VM's disk and static IP attachments and
its public ports with it.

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
2. **Keys in ssh-pubkeys**: yours in `current-workstations/`, Pi's in
   `automation/`. A VM built without them accepts no login
   ([First boot](#first-boot)).
3. **The provider lock file**, so CI and your machine use the same provider
   builds. Locally, from the repository root:

   ```bash
   terraform -chdir=terraform init -backend=false
   ```

   ```bash
   terraform -chdir=terraform providers lock -platform=linux_amd64 -platform=darwin_arm64 -platform=darwin_amd64
   ```

   and commit `terraform/.terraform.lock.hcl`. Renovate keeps it current.
4. **Required status checks** on `main` once the workflows have run once:
   `plan`, `Lint`, `Build authentik`, `Build ip-valet` and `VM test`.

The first merge to `main` then creates both VMs; then
[set each up from Pi](#setup-from-pi). Running Terraform locally works too,
with the `personal` AWS profile and a Cloudflare token:

```bash
terraform -chdir=terraform init -backend-config="bucket=tfstate-<ACCOUNT_ID>-us-east-2"
```

```bash
AWS_PROFILE=personal TF_VAR_cloudflare_zone_id=<zone ID> CLOUDFLARE_API_TOKEN=<token> terraform -chdir=terraform plan
```

## Cutover

A name marked `cutover = true` in `terraform/main.tf` keeps pointing at its
old server until it is listed in `dns_cutover` there. `auth` and
`bytebandit` are cut over. Each name moves on its own. Before the pull
request that adds a name:

1. Its VM built and healthy: for `auth`, authentik imported
   (infra-ansible's `stacks/authentik/README.md`, *Importing an existing
   authentik*); for `bytebandit`, ip-valet's secrets in place.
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

## Day to day

**What runs on the VMs:** ip-valet follows `main` here
([nixos/README.md](nixos/README.md)). authentik is infra-ansible's: `infra-run`
on Pi (its README, "Runs"). To log in, `ssh admin@<VM IPv4>`; the apply's output has the
addresses.

**SSH keys:** change them in ssh-pubkeys. infra-ansible installs them on
authentik; ip-valet gets them when `nixos/flake.lock` is updated.

**Rebuilding a VM:** bump its `generation` in `terraform/main.tf` and merge,
then, for authentik, [set it up from Pi](#setup-from-pi). Debian's next major release is a
rebuild too: change `blueprint_id`.

**Removing a VM** fails the plan on purpose (`prevent_destroy` on its disk):
remove the protection in its own pull request first, knowing the disk and
everything on it will be deleted.

## Security notes

- Merging to `main` here applies Terraform. A merge can rebuild a VM, whose
  services are then down until Pi's setup run. It also deploys to every NixOS
  VM: whoever can push to `main` has root there. `main` is protected; keep it
  that way. No update merges itself (`renovate.json`).
- Plans run only for branches of this repository, never forks, with a role
  that can read Lightsail and the state but change nothing (and cannot fetch
  SSH access details). Only `main`, through the `production` environment, can
  apply.
- The VMs hold no AWS credentials; Lightsail has no instance roles. Their
  secrets are infra-private's vault entries, which infra-ansible writes under
  `/srv/secrets`, each readable only by root or the service that uses it.
- SSH is open to the internet, keys only, and only for `admin` and `ansible`.
  Lightsail's browser SSH is off, and Lightsail's default key is never read.

## Costs

| Item | USD/month |
| --- | --- |
| Lightsail Medium, 4 GB (authentik) | 24.00 |
| Lightsail Small, 2 GB (ip-valet) | 12.00 |
| Two 16 GB data disks at $0.10/GB | 3.20 |
| S3 state bucket | < 0.10 |
| **Total** | **about 39.30** |

Borg's Storage Boxes are infra-ansible's, and not counted here.

## Not done yet

- `bootstrap/`: the IAM JSON files from `~/aws-bootstrap`.
