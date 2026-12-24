# Putting a service behind the ingress

Each application is a stack of its own: a directory in `stacks/`, and an entry
in `cloud.stacks` in the VM's `hosts/<vm>/stacks.nix`, with `after = [ "ingress" ]`
because the ingress creates the networks it joins
([`modules/stacks.nix`](../modules/stacks.nix) explains every setting).

The smallest working example is
[`tests/ingress/compose.whoami.yaml`](../tests/ingress/compose.whoami.yaml). The
two real ones are [authentik](../stacks/authentik/compose.yml), on `edge`, and
[ip-valet](../stacks/ip-valet/compose.yml), on networks of its own.

## The contract

1. **Join `edge`**, declared as external, with the one container that serves
   HTTP. Databases, workers and caches stay on the project's own network,
   where neither Traefik nor other applications can reach them. (To keep the
   application away from other applications too, give it a network of its
   own: [below](#a-network-of-its-own).)

   ```yaml
   services:
     web:
       networks: [default, edge]
   networks:
     edge:
       external: true
   ```

2. **Label it.** `traefik.enable=true` (nothing is exposed without it), a router
   rule naming the host, and the container port when the image exposes none or
   several:

   ```yaml
       labels:
         traefik.enable: "true"
         traefik.http.routers.myapp.rule: Host(`app.example.com`)
         traefik.http.services.myapp.loadbalancer.server.port: "8080"
   ```

   Router, service and middleware names are global across every application
   on the VM. Prefix them with the application's name.

3. **Publish no ports.** A published port is reachable from the internet
   without TLS, CrowdSec or Traefik's header handling, and it lets anyone forge
   `X-Forwarded-For`. Bind administrative ports to loopback
   (`"127.0.0.1:8090:8090"`) and reach them over SSH port forwarding.

4. **Trust Traefik's addresses only** for `X-Forwarded-For`. Traefik always
   connects from fixed addresses on `edge`:

   | | Address |
   | --- | --- |
   | IPv4 | `172.30.255.2` |
   | IPv6 | `fd27:5cba:a08c:1::2` |

   Trusting the whole `edge` subnet, or "all private ranges" (a common
   default), would let any other application on the VM claim any client
   address. On a network of its own, Traefik's address there is the one in that
   VM's `compose.override.yaml`.

5. **Point DNS at the VM**: add the name to the VM's `dns_records` in
   `terraform/main.tf`. The wildcard certificate covers every name one label
   below `holderhub.net`. A deeper name, or one in another zone, gets a
   certificate of its own through the same Cloudflare token, which must then
   cover its zone.

## What every router gets without asking

From the entry points, so no router can turn them off:

- HTTPS with the Let's Encrypt wildcard certificate, TLS 1.2+ with AEAD ciphers
  only, and no answer at all for unknown host names (strict SNI).
- Port 80 redirecting permanently to HTTPS.
- CrowdSec: banned addresses get 403, and every request is inspected by the
  AppSec WAF (virtual patches for known CVEs plus generic attack rules).
- `Strict-Transport-Security` for one year, `X-Content-Type-Options: nosniff`,
  no `Server` or `X-Powered-By` headers.
- Request headers clients could use to lie to your application are removed or
  replaced: `X-Forwarded-*` and `X-Real-Ip` (Traefik sets its own), the
  vendor client-address headers IP-detection libraries often check first
  (`X-Client-IP`, `True-Client-IP`, `CF-Connecting-IP`, `Fastly-Client-IP`,
  `X-Cluster-Client-IP`, `Forwarded`, `Forwarded-For`), the scheme hints
  `X-Forwarded-Ssl`, `X-Url-Scheme` and `Front-End-Https`, the path overrides
  `X-Original-URL` and `X-Rewrite-URL`, and any header whose name aliases
  another (`X_Forwarded_For`, `X.Auth.User`).
- Paths with an encoded NUL or backslash are refused; `;` in a query string
  reaches the application as `%3B` instead of splitting parameters.

## Opt-in middlewares

Add them to a router with
`traefik.http.routers.<name>.middlewares=<a>@file,<b>@file`:

| Middleware | Does | Use when |
| --- | --- | --- |
| `secure-headers@file` | `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy: strict-origin-when-cross-origin`, a restrictive `Permissions-Policy`, `Cross-Origin-Opener-Policy: same-origin` | The application sets none of these itself. **Not** when it does: Traefik would overwrite its values, which may be stricter (ip-valet sets `DENY` and `same-origin`). |
| `compress@file` | gzip/brotli/zstd responses | The application does not compress and its responses do not mix secrets with attacker-controlled input (BREACH). |
| `rate-limit@file` | 10 requests/s per client address, bursts of 30 | Login forms and APIs without their own throttling. |
| `authentik@docker` | Forward authentication through authentik | The application runs on authentik's VM ([authentik's README](../stacks/authentik/README.md)). |

For TLS 1.3 only: `traefik.http.routers.<name>.tls.options=modern@file`.

## Requiring a client certificate (mTLS)

For an API whose callers are machines you issue certificates to, such as
ip-valet's API, Traefik can refuse the TLS handshake to anyone without a
certificate from the endpoint's own CA:

```yaml
    labels:
      traefik.http.routers.myapi.tls.options: mtls-myapi@file
```

The VM's ingress needs `MTLS_CLIENT_CAS=myapi` in its `env` and the CA
certificate as `traefik/client-ca/myapi.pem` in its `files`
(`hosts/<vm>/stacks.nix`). Everything above still applies
behind the certificate, including CrowdSec and the WAF. Certificates cannot be
revoked, so keep a per-client credential in the application too. Setup,
issuing certificates and troubleshooting:
[operations.md](operations.md#client-certificate-mtls-endpoints).

Define your own middlewares as labels on your container; they are then
`<name>@docker`. Example, redirecting `www` to the apex:

```yaml
    labels:
      traefik.http.routers.site-www.rule: Host(`www.example.com`)
      traefik.http.routers.site-www.middlewares: site-www-to-apex
      traefik.http.middlewares.site-www-to-apex.redirectregex.regex: ^https://www\.(.+)
      traefik.http.middlewares.site-www-to-apex.redirectregex.replacement: https://$${1}
      traefik.http.middlewares.site-www-to-apex.redirectregex.permanent: "true"
```

(`$$` is Compose's escape for a literal `$`.)

## A network of its own

Every application on `edge` can reach every other one there. To isolate one,
the VM gets a network shared by Traefik and that application alone, defined in a
`compose.override.yaml` that the VM adds to its ingress (`files`, and last in
`COMPOSE_FILE`). ip-valet's is
[`stacks/ip-valet/ingress/compose.override.yaml`](../stacks/ip-valet/ingress/compose.override.yaml),
which explains each setting. The application then joins that network instead of
`edge` and tells Traefik to use it:

```yaml
services:
  web:
    networks: [default, edge-myapp]
    labels:
      traefik.enable: "true"
      traefik.docker.network: edge-myapp # required: Traefik defaults to edge
      traefik.http.routers.myapp.rule: Host(`app.example.com`)
networks:
  edge-myapp:
    external: true
```

Everything else is unchanged: the entry points still apply TLS, CrowdSec and
the edge headers, and clients' addresses still arrive in `X-Forwarded-For`,
now from Traefik's fixed address on `edge-myapp`. Never rename a network once it
is deployed: Compose refuses to reuse it under another key.

## Letting CrowdSec read the application's own log

CrowdSec reads any container on the VM that opts in by label, for example
failed logins for authentik:

```yaml
    labels:
      crowdsec.enable: "true"
      crowdsec.labels.type: authentik
```

The parser for that type must be loaded in that VM's CrowdSec. Bans then use the
client address the application logs, which is only right if step 4 above is done.
The parser reads only containers labelled with its type, so other applications on
the VM are unaffected.

Vendor the parser and its scenarios, pinned by digest, and mount them with an
overlay of the VM's own, as authentik's VM does
([`stacks/authentik/ingress/`](../stacks/authentik/ingress/crowdsec-authentik.yaml),
[why and how to update it](../stacks/authentik/ingress/crowdsec/README.md)).
`CROWDSEC_EXTRA_COLLECTIONS` in the VM's `env` installs a hub collection at every
start instead, but CrowdSec does not start if it cannot: a community collection
that disappears from the hub would take every site on the VM down five minutes
later.

## Checklist

- [ ] Only the HTTP container is on `edge` (or its own network, with
      `traefik.docker.network`); nothing publishes ports.
- [ ] Router, service and middleware names carry the application's prefix.
- [ ] The application trusts `X-Forwarded-For` from Traefik's address(es) on its network only.
- [ ] The name is in `dns_records`, and the stack is `after` the ingress.
- [ ] `curl -sI https://<host>` shows the certificate is valid and HSTS is set.
