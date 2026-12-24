# authentik

The [authentik](https://goauthentik.io/) stack for the authentik VM: server,
worker and PostgreSQL, behind the [Traefik + CrowdSec ingress](../ingress), at
**<https://auth.holderhub.net>**.

`compose.yml` is what the VM runs: merging a change to it deploys it. How
that works, the backup and the secrets' file are in
[nixos/README.md](../../README.md). This repository is **public**: it holds no
secret in the clear.

```
 internet ──► Traefik + CrowdSec (ingress stack) ──"edge"──► server :9000
                                                              │
                                    "backend" (internal) ─────┼─── worker ──"egress"──► SMTP, webhooks, sources
                                                              │
                                                          postgresql (no route out)
```

## Differences from upstream

`compose.yml` is adapted from
[authentik's own](https://docs.goauthentik.io/compose.yml). Keep these
differences on every upgrade. `ci/check-compose.sh` fails on most of them being
undone.

| Upstream | Here | Why |
| --- | --- | --- |
| `${AUTHENTIK_TAG:-…}` image tags | Tag and digest, updated by Renovate | Reproducible, reviewable updates |
| Named volume for Postgres, `./data` and `./custom-templates` beside the compose file | Bind mounts under `/srv/authentik` on the data disk | Survives a VM rebuild, and the nightly backup takes it |
| `.env` file and `${VAR}` placeholders | `env_file: /srv/secrets/authentik.env` on every service; no placeholders; non-secret settings written out | Public repository. authentik reads the database password from `POSTGRES_PASSWORD` (`env://`), so it is stored once. |
| Ports 9000 and 9443 published | No published ports; the server joins `edge` with the alias `authentik` | Nothing reaches authentik around CrowdSec, and nobody can forge `X-Forwarded-For` |
| authentik trusts `X-Forwarded-For` from every private range | Only from Traefik's fixed addresses on `edge` (`172.30.255.2`, `fd27:5cba:a08c:1::2`) | Any other container on `edge` could claim any client address |
| Worker with the Docker socket, `./certs` and `user: root` | None of them; a one-shot `init` service gives `/srv/authentik/data` to uid 1000 instead | The socket is root on the host. The embedded outpost needs neither, and certificates are managed in the UI. |
| Default container privileges | Read-only root filesystems, every capability dropped (Postgres keeps the five its entrypoint needs to drop to its own user), `no-new-privileges`, memory and process limits, rotated logs | Least privilege, as in the ingress stack |
| One default network | `backend` (internal) for all three, `egress` for the worker only; the server's way out is `edge` | Postgres has no route out and nothing outside the project reaches it |
| Startup analytics on | `AUTHENTIK_DISABLE_STARTUP_ANALYTICS=true` | No telemetry, as in the ingress stack |

authentik already sends `X-Frame-Options: DENY` and `Referrer-Policy:
same-origin`, which are stricter than the ingress's opt-in `secure-headers@file`,
so the router does not use it. Every router still gets the ingress's TLS,
CrowdSec bouncer and WAF, HSTS and header stripping.

## Secrets

One, `authentik-env` in [`secrets/authentik.yaml`](../../secrets/authentik.yaml),
encrypted: the lines of `/srv/secrets/authentik.env`, which the VM writes before
every start, for root alone. A change restarts the stack.

| Variable | What it is |
| --- | --- |
| `POSTGRES_PASSWORD` | The database password. Postgres takes it when it initialises an empty `/srv/authentik/postgres`, and only then: never change it while that directory exists. |
| `AUTHENTIK_SECRET_KEY` | Signs sessions and tokens. Changing it signs everyone out. |
| `AUTHENTIK_BOOTSTRAP_PASSWORD` | `akadmin`'s password, for a [new install](#a-new-install) only |
| `AUTHENTIK_EMAIL__PASSWORD` | If [email](#email) is set up |

A `$` in a value is written `$$`: Compose reads env files that way.
`docker compose config` prints the environment, secrets included: use
`--quiet`, and never paste its output anywhere.

## State and backups

| Path on the VM | Holds |
| --- | --- |
| `/srv/authentik/postgres` | PostgreSQL's data directory |
| `/srv/authentik/data` | Uploaded media (icons, backgrounds), owned by uid 1000 |
| `/srv/authentik/custom-templates` | Custom email and page templates, read-only in the containers |

The nightly run copies all of it with every container stopped, so the data
directory is consistent and restores as it is, into the same major version of
PostgreSQL ([nixos/README.md](../../README.md#restoring)). Nobody can sign in
for those minutes, at 04:30: ip-valet's run comes half an hour later, so
authentik is back when ip-valet starts.

## A new install

Only on an empty data disk, and never by accident: on an empty database
authentik offers its setup page to whoever opens the site first. To bring back
an authentik that was lost, [restore](../../README.md#restoring) `/srv` before
the stack starts.

1. Before the first start, give `authentik-env` a new `POSTGRES_PASSWORD`,
   `AUTHENTIK_SECRET_KEY` and `AUTHENTIK_BOOTSTRAP_PASSWORD` (`openssl rand -hex
   32` for each). With the last one, the setup page is closed; the smoke test
   checks that.
2. The first start applies every migration: two minutes or more.
3. Sign in at <https://auth.holderhub.net> as `akadmin` with the bootstrap
   password. Create your own administrator account with MFA, then deactivate
   `akadmin`. Deactivate, don't delete: authentik recreates a missing `akadmin`,
   active and in the `authentik Admins` group.
4. Remove the `AUTHENTIK_BOOTSTRAP_PASSWORD` line. It only takes effect on the
   first start.

## Updates

Renovate opens a pull request for every image update; the server, worker and
`init` images change together. None merges itself: merging deploys. Patches for
the running line (2026.11.1 to 2026.11.2) and the next line (2026.11 to 2027.2)
come apart.

On each, the `authentik smoke test` starts the new images
([Checks](#checks)), and its job summary shows what changed in authentik's own
compose file between the two versions.

Before merging a new version:

- Read its release notes, and for a new release line its upgrade notes.
- If its compose file changed, port what applies, on Renovate's branch:
  - new or changed environment variables: into `compose.yml`, or into
    `authentik-env` if they hold secrets;
  - new services or volumes: bind-mounted under `/srv/authentik`;
  - never a new major version of Postgres ([below](#postgresql-major-upgrades));
  - never published ports, the Docker socket, `/certs`, `user: root`, `.env` or
    `${VAR}`: this setup replaces them on purpose.
- authentik only migrates forward, so going back takes a restore: check that
  last night's backup is there (`sudo borg-run list` on the VM).
- The outposts must never be newer than the server: merge this before
  ip-valet's.

After it, sign in, and check whatever relies on authentik.

### PostgreSQL major upgrades

A major upgrade needs a dump and restore, never a plain image bump. Suspend
comin (`sudo comin suspend`), stop the server and the worker, take a `pg_dump`
(`docker exec authentik-postgresql-1 pg_dump --username authentik authentik`),
stop the stack, move `/srv/authentik/postgres` aside, merge the image's change,
start PostgreSQL alone on the empty directory, restore, then resume comin.
authentik must not start before the restore: see [A new
install](#a-new-install).

## Forward authentication

The server's labels define the middleware `authentik@docker` (the embedded
outpost, forward auth in single-application mode). It serves applications **on
this VM only**: an application opts in with
`traefik.http.routers.<app>.middlewares=authentik@docker`, plus a router for
``Host(`<app host>`) && PathPrefix(`/outpost.goauthentik.io/`)`` pointing at
the `authentik` service.

An application elsewhere, such as [ip-valet](../ip-valet/README.md), runs an
authentik **proxy outpost** beside it instead. Its Traefik cannot send
forward-auth requests to `https://auth.holderhub.net`: this VM's Traefik treats
it like any client, and drops the `X-Forwarded-Host` and `X-Forwarded-Uri`
headers that tell authentik which application and URL a request is for.

## Base URL

authentik builds the links it generates from its **Base URL** setting, and
2026.11 and later refuse to start without one. `compose.yml` sets
`AUTHENTIK_WEB__BASE_URL` to `https://auth.holderhub.net`, the router's host,
on the server and the worker.

authentik copies that value into the setting only while the setting is empty.
After that the variable does nothing. To move authentik to another host name,
change the setting in the admin interface (**System → Settings**), then the
router's host and this variable to match.

## Email

Not configured. To send email (recovery, notifications), add the non-secret
settings to `x-authentik-environment` in `compose.yml`, for example
`AUTHENTIK_EMAIL__HOST`, `AUTHENTIK_EMAIL__PORT`, `AUTHENTIK_EMAIL__USERNAME`,
`AUTHENTIK_EMAIL__USE_TLS` and `AUTHENTIK_EMAIL__FROM`, and
`AUTHENTIK_EMAIL__PASSWORD` to `authentik-env`. The worker sends mail through
the `egress` network.

## CrowdSec bans for failed sign-ins

The ingress's CrowdSec reads the server's log (its `crowdsec.*` labels) and
bans from this VM, for 4 hours, an address that:

- fails to sign in more than 5 times in quick succession (5 leak out every
  100 seconds), wrong passwords and unknown usernames alike;
- or tries more than 5 different usernames within about 5 minutes.

The parser and scenarios are the community hub collection `firix/authentik`,
vendored and pinned in [`ingress/crowdsec/`](ingress/crowdsec/README.md) and
loaded through `ingress/crowdsec-authentik.yaml`, which
[`hosts/authentik/stacks.nix`](../../hosts/authentik/stacks.nix) adds to the
ingress.

The address banned is the one authentik logs. That is the client's only
because authentik trusts `X-Forwarded-For` from Traefik's addresses alone
(`AUTHENTIK_LISTEN__TRUSTED_PROXY_CIDRS`): otherwise anyone could put an
address of their choice in the header and have it banned.

To lift a ban, your own after a run of typos, say:

```bash
docker exec ingress-crowdsec-1 cscli decisions delete --ip <address>
```

## Checks

- `ci/check-compose.sh`, on every pull request (`Build authentik`): static
  checks of `compose.yml` against [Differences from
  upstream](#differences-from-upstream), and that the vendored CrowdSec files are
  the hub's.
- `ci/smoke-test.sh`, on a pull request that changes this stack or the ingress
  (`authentik smoke test`): starts `compose.yml` as deployed, with throwaway
  secrets, and checks every service healthy and the reported version; the Base
  URL setting; the containers' privileges and networks; `X-Forwarded-For`
  believed from Traefik's addresses only; initial setup closed; and failed
  sign-ins getting the client banned by the ingress's CrowdSec image, so an
  authentik release that changes what it logs fails there.
