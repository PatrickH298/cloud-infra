# bootstrap/

A record of the one-time AWS account setup that Terraform does not manage:
the GitHub OIDC identity provider and the two roles the workflows assume.
None of it is secret.

Commit the trust and permission policies from `~/aws-bootstrap` here, as
they are applied in the account.

## What the code here needs from them

| Role | Used by | Needs |
| --- | --- | --- |
| `gha-terraform-plan` | `plan` job, pull requests from this repository's branches | `lightsail:Get*` and `lightsail:Is*` (the plan refreshes instances, disks, static IPs and ports; `ci/check-lightsail-ids.sh` calls `GetBlueprints` and `GetBundles`), with the explicit deny on `GetInstanceAccessDetails` and `GetRelationalDatabaseMasterUserPassword`; read the state; write and delete only `*.tflock` (`plan` and `terraform console` take the lock) |
| `gha-terraform-apply` | `apply` job, environment `production` | `lightsail:*` (the disk attachment stops an instance before detaching its disk; the first instance in the region creates Lightsail's default key pair); read and write the state |

The Cloudflare tokens: `CLOUDFLARE_API_TOKEN_READ` needs *Zone / DNS / Read*
(the plan reads existing records, `terraform/dns.tf`), `CLOUDFLARE_API_TOKEN`
*Zone / DNS / Edit*, both for holderhub.net only. The VMs' own tokens, for
certificates, are separate: one per VM, in infra-private's vault, which
infra-ansible writes to the VM.
