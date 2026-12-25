# ip-valet

> **Shut down on January 2, 2027**, in favour of [NetBird](../netbird/README.md).
> The VM no longer runs this stack. The VM, its data disk (`/srv/ip-valet`), its
> secrets, its DNS names and its nightly backup are still there. To turn it back
> on, add `./ip-valet.nix` to the imports in
> [`hosts/ip-valet/default.nix`](../../hosts/ip-valet/default.nix). What follows
> describes it as it ran.

The [ip-valet](https://github.com/PatrickH298/ip-valet) stack for the ip-valet
VM: the API server, the SSO web client (sso-web), PostgreSQL, and an
[authentik](https://goauthentik.io/) proxy outpost, behind the
[Traefik + CrowdSec ingress](../../docs/ingress.md). authentik itself runs on its own VM,
at <https://auth.holderhub.net>.

`compose.yml` is what the VM runs: merging a change to it deploys it. How
that works, the backup and the secrets' file are in
[nixos/README.md](../../README.md). This repository is **public**: it holds no
secret in the clear, and who may register what (sso-web's rules) lives on the
VM's data disk ([Rules](#rules)).

```
                       ┌──"edge-ipvalet-site"────► sso-web :8091 (site), :8092 (detection) ──"sso-egress"──► auth.holderhub.net
 internet ──► Traefik ─┤                             │
  + CrowdSec           │                          "sso-api"
  (ingress stack)      │                             ▼
                       ├──"edge-ipvalet-api"─────► API :8080 ◄── workers, clients; dashboard, you (/v1/admin/)
                       │   mTLS only (CA ipvalet)    │
                       │                             │
                       │                           "db"
                       │                             ▼
                       │                         PostgreSQL
                       │
                       └──"edge-ipvalet-outpost"─► authentik outpost :9000 ──"outpost-egress"──► auth.holderhub.net
```

## Endpoints

| URL | Serves | Who gets in |
| --- | --- | --- |
| <https://bytebandit.holderhub.net> | sso-web, the registration site | People with an authentik session (forward auth through the outpost); the site then signs them in itself with OpenID Connect, without a second prompt |
| `https://bytebandit.holderhub.net/outpost.goauthentik.io/` | The outpost's own sign-in callback and sign-out | Anyone: it is the way in |
| `https://ipv4-detect.holderhub.net`, `https://ipv6-detect.holderhub.net` | sso-web's address detection, one family each | Anyone, but it answers only with a token the signed-in site issued |
| `https://ipvalet-api.holderhub.net` | The API: the client and worker APIs, and under `/v1/admin/` the admin API; no metrics | Only clients presenting a certificate from ip-valet's client CA (Traefik refuses the TLS handshake otherwise), and then only with a key of the right kind: client or worker keys for the client and worker APIs, admin keys for the admin API |

The four names are one label under `holderhub.net`, so the ingress's wildcard
certificate covers them and they never appear one by one in Certificate
Transparency logs. To use other names, change them in `compose.yml` (the
routers' rules and sso-web's URLs), in authentik and in DNS; the CI checks read
them from `compose.yml`.

## Design

`compose.yml` starts from ip-valet's own example
(`deploy/compose.example.yaml` there). These differences are deliberate; keep
them when you port changes from it. `ci/check-compose.sh` fails on most of
them being undone.

| ip-valet's example | Here | Why |
| --- | --- | --- |
| `:main` image tags | Tag and digest, updated by Renovate | Reproducible, reviewable updates; merging is deploying |
| Named volumes | PostgreSQL's data bind-mounted at `/srv/ip-valet/postgres` on the data disk | Survives a VM rebuild. Nothing else holds state. |
| Secrets in the file or in `./secrets` | Files under `/srv/secrets/ip-valet/<service>/`, one directory per service, read through ip-valet's `*_FILE` variables, PostgreSQL's `POSTGRES_PASSWORD_FILE` and authentik's `file://` | Public repository. Each container sees its own secrets and no others. No `.env`, no `${VAR}`. |
| sso-web's rules in the file | In `/srv/ip-valet/config/sso-web/rules.conf` on the data disk, mounted read-only (`IPVALET_SSO_RULES_FILE`) | Who may register what stays out of the public repository, and survives a rebuild of the VM ([Rules](#rules)) |
| One network for everything | PostgreSQL on the internal `db` network, which only the API shares, with a password | Nothing else can reach the database, and it has no route out |
| All ports published | None. Traefik reaches each service over a network it shares with that service alone | Nothing reaches ip-valet around TLS, CrowdSec and the WAF, and nobody can forge `X-Forwarded-For` |
| One default network | One network per pair of containers that talk, internal unless it is a service's own way out ([Networks](#networks)) | The API, the site, the outpost and the database cannot reach one another except where they must; the API and PostgreSQL have no route out |
| Every peer's `X-Forwarded-For` believed | Only Traefik's fixed address on the service's own network | Otherwise any other container could claim any address, and sso-web registers the address it detects |
| The API's port published | No port published for any service; the API, admin API (`/v1/admin/`) included, only through Traefik, with a client certificate; `IPVALET_METRICS=false` | Reachable from anywhere you hold a certificate, and then only as far as your key goes: admin keys for the admin API. Without the ingress, nothing outside reaches the API or the site, a dashboard or client included: only a container attached to their Docker networks could. Metrics need no key, and nothing scrapes them. |
| No dashboard, UniFi worker | Not here | The dashboard runs where you are ([Administration](#administration)); the worker runs beside the firewall it manages; both reach the API over mTLS |
| Default privileges | Read-only root filesystems, every capability dropped (PostgreSQL keeps the five its entrypoint needs to drop to its own user), `no-new-privileges`, memory and process limits, rotated logs | Least privilege, as in the ingress stack |

Every container has a healthcheck: the images' own for the API (`/readyz`,
which needs the database too), sso-web (`/healthz`) and the outpost, and
`pg_isready` for PostgreSQL. sso-web starts once the API is healthy. Traefik
routes only to healthy containers: while one starts, or turns unhealthy (the
API without its database, for example), its host names answer 404. sso-web
sets its own Content-Security-Policy, frame and referrer policies,
so it does not take the ingress's opt-in `secure-headers@file`, which would
overwrite them with weaker ones.

### Networks

| Network | Members | Internal | Carries |
| --- | --- | --- | --- |
| `edge-ipvalet-api` | Traefik (`172.30.250.2`), API | yes | Requests to the API |
| `edge-ipvalet-site` | Traefik (`172.30.251.2`), sso-web | yes | Requests to the site and the detection hosts |
| `edge-ipvalet-outpost` | Traefik (`172.30.252.2`), outpost | yes | Forward-auth checks and the outpost's own pages |
| `ip-valet_db` | API, PostgreSQL | yes | The API's database connection, to `postgres:5432` |
| `ip-valet_sso-api` | sso-web, API | yes | sso-web's API calls, to `http://api:8080`, with its client key (the admin API refuses it) |
| `ip-valet_sso-egress` | sso-web | no | sso-web to authentik (OpenID Connect) |
| `ip-valet_outpost-egress` | outpost | no | The outpost to authentik (API and websocket) |

The three `edge-ipvalet-*` networks belong to the ingress stack, which creates
them from `ingress/compose.override.yaml`. No ip-valet container is on the
shared `edge` network.

## Secrets

In [`secrets/ip-valet.yaml`](../../secrets/ip-valet.yaml), encrypted. Before
every start the VM writes each one to its file under `/srv/secrets/ip-valet`
([`hosts/ip-valet/ip-valet.nix`](../../hosts/ip-valet/ip-valet.nix)): one
directory per service, mounted read-only into that service alone, owned by the
user it runs as. A changed secret restarts the stack.

| Secret | File | Owner | Where it comes from |
| --- | --- | --- | --- |
| `ipvalet-postgres-password` | `postgres/password`, and in `api/database-url` | 70, 65532 | Any long random string without `/`, `@`, `:` or `%` (`openssl rand -hex 32`) |
| `ipvalet-sso-web-api-key` | `sso-web/api-key` | 65532 | sso-web's ip-valet client key, from ip-valet's admin API ([First deploy](#first-deploy), step 2) |
| `ipvalet-sso-web-oidc-client-secret` | `sso-web/oidc-client-secret` | 65532 | authentik's OAuth2 provider for ip-valet (step 1) |
| `ipvalet-outpost-token` | `outpost/token` | 1000 | authentik (step 1) |

**The database password** is set when PostgreSQL initialises an empty
`/srv/ip-valet/postgres`, and only then. To change it later, change the role's
password first, over PostgreSQL's socket, which needs none:

```bash
docker exec -it ip-valet-postgres-1 psql --username ipvalet --dbname ipvalet --command '\password'
```

then the secret, with the same value. The API is without its database until
that merge has reached the VM.

## Rules

Who may register what: sso-web's rules, mapping authentik users and groups to
ip-valet realms, lifetimes and manual entry. ip-valet's
[sso-web README](https://github.com/PatrickH298/ip-valet/blob/main/clients/sso-web/README.md#rules)
explains them, and its
[example file](https://github.com/PatrickH298/ip-valet/blob/main/deploy/sso-web-rules.example.conf)
every key. They live in `/srv/ip-valet/config/sso-web/rules.conf` on the data
disk, not in this public repository, so they survive a rebuild of the VM, and
Borg backs them up with the rest of `/srv/ip-valet`. sso-web reads the file
(`IPVALET_SSO_RULES_FILE`) from its directory, mounted read-only; CI fails if
a rule variable (`IPVALET_SSO_RULE_<NAME>`) comes back into `compose.yml`.

Each rule is a name, then `key=value` pairs. A line starting with a space
continues the rule above; `#` starts a comment:

```bash
sudo install -d -m 0750 -o root -g 65532 /srv/ip-valet/config/sso-web && sudo install -m 0640 -o root -g 65532 /dev/stdin /srv/ip-valet/config/sso-web/rules.conf <<'EOF'
# Users: 12 hours at home, one click.
users    group=ip-valet-users realm=home max_ttl=12h

# Admins: up to 30 days, a week per click, and they may type in addresses.
admins   group=ip-valet-admins realm=home max_ttl=30d ttl=7d
         manual=yes
EOF
```

Group names are authentik's, compared exactly. Each realm a rule names must
exist in ip-valet, with a worker subscribed to it, and sso-web's client must be
bound to it. The file is readable by sso-web's user (group 65532) and root
only.

**Changing the rules:** edit the file, then restart sso-web, which reads it at
start, and check it. Nothing deploys: the repository did not change.

```bash
sudoedit /srv/ip-valet/config/sso-web/rules.conf
```

```bash
docker restart ip-valet-sso-web-1 && docker exec ip-valet-sso-web-1 ipvalet-sso-web check
```

A mistake in the file stops sso-web, and its log names the line and the
rule.

## Message

The site shows `IPVALET_SSO_MESSAGE`, in `compose.yml`, at the top of its page:
that ip-valet is deprecated, will be shut down on January 2, 2027, and how to
move to NetBird. It is public, like the rest of this repository. Merging a
change to it restarts sso-web.

## First deploy

Only on an empty data disk. A rebuilt VM finds everything on its disk.

### 1. authentik

In authentik's admin interface at <https://auth.holderhub.net/if/admin/>.

1. **Groups** (Directory → Groups): those your rules name, for example
   `ip-valet-users` and `ip-valet-admins`, with their members.
2. **The site's sign-in**: Applications → Applications → **Create with
   provider**:
   - Application: name `ip-valet`, slug **`byte-bandit-sso`** (it is part of
     the issuer URL in `compose.yml`).
   - Provider: **OAuth2/OpenID Provider**, authorization flow
     `default-provider-authorization-implicit-consent`, client type
     *Confidential*, client ID: `compose.yml`'s `IPVALET_SSO_OIDC_CLIENT_ID`
     (either way round),
     grant type *Authorization code* (authentik refuses sign-in with
     `invalid_request` without it), redirect URI *Strict*
     `https://bytebandit.holderhub.net/auth/callback`, signing key *authentik
     Self-signed Certificate* (required: sso-web refuses tokens signed with the
     client secret), no encryption key, the default `openid`, `email` and
     `profile` scope mappings.
   - Keep the **client secret**, for `ipvalet-sso-web-oidc-client-secret`.
   - ip-valet's guide explains each setting:
     [clients/sso-web/docs/authentik.md](https://github.com/PatrickH298/ip-valet/blob/main/clients/sso-web/docs/authentik.md).
3. **Forward auth**: Applications → Applications → **Create with provider**:
   - Application: name `ip-valet (forward auth)`, slug
     `ip-valet-forward-auth`, launch URL `blank://blank`, so only one ip-valet
     tile shows in people's library.
   - Provider: **Proxy Provider**, *Forward auth (single application)*,
     external host `https://bytebandit.holderhub.net`, authorization flow
     `default-provider-authorization-implicit-consent`.
4. **Who may use it**: on each of the two applications' *Policy / Group / User
   Bindings*, bind the groups your rules name. Without bindings every
   authentik user passes forward auth (sso-web would still turn away anyone
   its rules do not take).
5. **The outpost**: Applications → Outposts → Create: name `ip-valet`, type
   *Proxy*, integration *none* (this stack deploys it), the
   application `ip-valet (forward auth)`. In its advanced settings, set
   `authentik_host: https://auth.holderhub.net/`. Save, then **View Deployment
   Info**: keep the token (`AUTHENTIK_TOKEN`), for `ipvalet-outpost-token`.

### 2. ip-valet: an admin key, a realm, a worker and sso-web's client

Write the [rules](#rules) first. sso-web stays unhealthy, and the stack's unit
fails, until it has its key; the API is up meanwhile.

Create an admin key for yourself. It is printed once: keep it in your password
manager.

```bash
docker exec ip-valet-api-1 ipvalet-api create-admin-key --name bootstrap --expires 90d
```

Then, on your machine, with your client certificate
([Client certificates](#client-certificates)):

```bash
read -rsp 'Admin key: ' ADMIN_KEY; echo
```

```bash
api() { curl -sS --fail-with-body --cert client.pem --key client.key -H "Authorization: Bearer $ADMIN_KEY" -H 'Content-Type: application/json' "https://ipvalet-api.holderhub.net$@"; }
```

The realm your rules name (`home` in the example), a worker subscribed to it
(an entry no worker would apply is refused), and a client for sso-web bound to
it:

```bash
api /v1/admin/realms -d '{"name": "home"}'
```

```bash
WORKER_ID=$(api /v1/admin/workers -d '{"name": "unifi-home", "label": "UniFi at home", "ipv4": true, "ipv6": true}' | jq -r .id)
```

```bash
api "/v1/admin/workers/$WORKER_ID/subscriptions" -d '{"realm": "home", "user": "*", "group": "*"}'
```

```bash
CLIENT_ID=$(api /v1/admin/clients -d '{"name": "sso-web", "realms": ["home"]}' | jq -r .id)
```

sso-web's key, printed once:

```bash
api /v1/admin/keys -d "{\"kind\": \"client\", \"client_id\": \"$CLIENT_ID\", \"name\": \"sso-web\"}" | jq -r .key
```

The dashboard does the same with forms, if you prefer
([Administration](#administration)). The worker's own key comes from its
page there, or `{"kind": "worker", "worker_id": ...}`.

Put it in `ipvalet-sso-web-api-key`. Once the VM has deployed that, check the
configuration, authentik, the key and every realm the rules name:

```bash
docker exec ip-valet-sso-web-1 ipvalet-sso-web check
```

### 3. Try it

Open <https://bytebandit.holderhub.net>: authentik asks you to sign in, then
the site shows your addresses. Point the UniFi worker at the API next
([Client certificates](#client-certificates)).

## Administration

The admin API is at `https://ipvalet-api.holderhub.net/v1/admin/`, behind two
locks: a client certificate from ip-valet's CA, checked by Traefik before any
request exists, and an admin key, checked by the API, which refuses a worker's
or client's key there. Use it
with `curl` (as in [First deploy](#first-deploy)) or from the admin dashboard,
running where you are, with its own certificate and key. For example, with
the dashboard's certificate, key and admin key in `~/.ipvalet/dashboard/`:

```bash
docker run --rm -p 127.0.0.1:8090:8090 -e IPVALET_DASHBOARD_API_URL=https://ipvalet-api.holderhub.net -e IPVALET_DASHBOARD_API_CLIENT_CERT_FILE=/certs/client.crt -e IPVALET_DASHBOARD_API_CLIENT_KEY_FILE=/certs/client.key -e IPVALET_DASHBOARD_API_KEY_FILE=/certs/api-key -v "$HOME/.ipvalet/dashboard:/certs:ro" -v ipvalet-dashboard:/data ghcr.io/patrickh298/ip-valet-dashboard:main
```

The dashboard reloads a renewed certificate from the mounted directory without
a restart. Give it its own admin key, with an expiry, so its changes show as
its own in the audit log and it can be revoked alone. Admin keys from
`create-admin-key` can expire (`--expires`); the dashboard's overview lists
keys about to.

**When the ingress is down,** so is administration from outside: no service
publishes a port, so neither the dashboard nor any client reaches the API (or
the site) until the ingress is back. sso-web and the API keep talking over
`sso-api`, and workers keep expiring addresses on their own. On the VM,
`docker exec ip-valet-api-1 ipvalet-api create-admin-key` still works: it
talks to the database, not the network.

## Client certificates

One CA, ip-valet's (endpoint name `ipvalet` in the ingress), for every client
of `https://ipvalet-api.holderhub.net`: each worker and client elsewhere, such
as the UniFi worker beside the firewall, each dashboard, and you. It is a
second lock in front of the API's keys: Traefik checks the certificate before
any request exists, the API checks the key, and the key's kind decides what it
may do. A certificate cannot be revoked (Traefik checks no revocation lists),
so keep them short-lived; a key can be revoked on its own, in the dashboard.

The CA and certificates are made exactly as in the ingress stack's
[operations guide](../../docs/operations.md#client-certificate-mtls-endpoints),
with the endpoint name `ipvalet`:

1. **The CA**, on your own machine, never on a VM: `ipvalet-ca.key` (keep it
   offline) and its certificate, which is
   [`hosts/ip-valet/client-ca.pem`](../../hosts/ip-valet/client-ca.pem). A
   certificate, not a key: public.
2. **Per worker, dashboard or person**: the client makes its key and a
   request; you sign it for 30 days with the CA.
3. **The worker**: `IPVALET_UNIFI_API_URL=https://ipvalet-api.holderhub.net`,
   `IPVALET_UNIFI_API_CLIENT_CERT_FILE` and `IPVALET_UNIFI_API_CLIENT_KEY_FILE`
   pointing at the certificate and key, in a mounted directory so renewals load
   without a restart. No CA setting: the server certificate is Let's
   Encrypt's. ip-valet's
   [deployment guide](https://github.com/PatrickH298/ip-valet/blob/main/deploy/README.md#mutual-tls-to-the-api)
   has the details.

Check from the worker's machine:

```bash
curl --cert client.pem --key client.key https://ipvalet-api.holderhub.net/healthz
```

Without a certificate the handshake fails (`alert certificate required`), and
with another CA's (`alert unknown ca`); the ingress guide's table explains the
other alerts. sso-web needs none: it calls the client API directly over
`sso-api`, inside the VM.

## State and backups

| Path on the VM | Holds |
| --- | --- |
| `/srv/ip-valet/postgres` | PostgreSQL's data directory |
| `/srv/ip-valet/config/sso-web/rules.conf` | sso-web's rules |

Nothing else holds state: the outpost's and sso-web's sessions are in memory
and end with the container (people pass through authentik again, without a
prompt while their authentik session lasts). Workers remove expired addresses
on their own, so an outage of this VM leaves no expired access in place.

The nightly run copies both with every container stopped, so the data
directory is consistent and restores as it is, into the same major version of
PostgreSQL ([nixos/README.md](../../README.md#restoring)).

## Updates

Renovate opens a pull request for every image update. None merges itself:
merging deploys.

| Pull request | What it is | Before merging |
| --- | --- | --- |
| **ip-valet images** | New digests of `ip-valet-api:main` and `ip-valet-sso-web:main`, together. ip-valet publishes no releases yet: its images follow its main branch, rebuilt on every change and weekly. | Read the ip-valet commits since the last update, especially API or configuration changes |
| **authentik outpost** | `ghcr.io/goauthentik/proxy`, patches for the running line apart from the next line | Update authentik first: an outpost must never be newer than its server |
| **postgres** | New digests of `postgres:18-alpine` (minor versions and image fixes) | Majors never come this way (below) |

CI starts them on the pull request (`ip-valet smoke test`, `ci/smoke-test.sh`),
with the ingress and authentik beside them, and checks this README's promises
end to end: the client certificates, the sign-in through authentik, a
registration reaching the API, and each container's privileges and networks.
`Build ip-valet` fails if the outpost is newer than
[authentik](../authentik/README.md) here.

After merging, for the API and sso-web:

```bash
docker logs --tail 50 ip-valet-api-1
```

```bash
docker exec ip-valet-sso-web-1 ipvalet-sso-web check
```

### PostgreSQL major upgrades

A major upgrade needs a dump and restore, never a plain image bump. Suspend
comin (`sudo comin suspend`), take a `pg_dump` (`docker exec
ip-valet-postgres-1 pg_dump --username ipvalet ipvalet`), stop the stack, move
`/srv/ip-valet/postgres` aside, merge the image's change, start PostgreSQL
alone on the empty directory (it takes the password in `postgres/password`),
restore, then resume comin.
