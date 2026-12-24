# The ingress

What stands between the internet and the applications on each VM:
[Traefik](https://traefik.io/traefik) terminates TLS and routes to the
applications, and [CrowdSec](https://www.crowdsec.net/) bans abusive addresses
and inspects every request with its AppSec WAF, through the
[bouncer plugin](https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin).

It is a compose stack, [`stacks/ingress`](../stacks/ingress), the same on every
VM. Applications are not defined in it: each is a stack of its own, joins the
`edge` network (or a network of its own) and describes its routes with labels
([adding-a-service.md](adding-a-service.md)). Running it is in
[operations.md](operations.md).

```
                  internet: TCP 80 and 443, IPv4 and IPv6
                      │
                      ▼
  ┌──────────────────────────────────────┐  LAPI + AppSec   ┌───────────────┐
  │ traefik                              │────────────────► │ crowdsec      │──► hub, community
  │  :80  redirect to HTTPS              │ "crowdsec" net   │               │    blocklist
  │  :443 TLS, crowdsec, edge headers    │ (internal)       │               │
  └──────┬───────────────────────┬───────┘                  └───────┬───────┘
         │ "edge" (shared)       │ internal                         │ internal
         ▼                       ▼                                  ▼
  ┌──────────────┐   ┌────────────────────────┐   ┌──────────────────────────────┐
  │ applications │   │ socket-proxy-traefik   │   │ socket-proxy-crowdsec        │
  │ own stacks   │   │ GET containers, events │   │ GET containers, events, logs │
  └──────────────┘   └───────────┬────────────┘   └──────────────┬───────────────┘
                                 └── /var/run/docker.sock (ro) ──┘
```

## What it does

- **TLS**: a Let's Encrypt wildcard for `holderhub.net` through Cloudflare
  DNS-01, with a token limited to that zone. TLS 1.2 and later with
  forward-secret AEAD suites, post-quantum key exchange where clients support it,
  strict SNI, HSTS.
- **CrowdSec on every router, no opt-out**: IP decisions (local scenarios plus the
  community blocklist) and request-time WAF inspection, on both ports. CrowdSec
  reads Traefik's access log through the Docker API: no log file, no shared
  volume. Applications can opt their own logs in, as authentik does for failed
  sign-ins.
- **Clients cannot lie about themselves**: forwarded headers, vendor
  client-address headers, scheme hints, path overrides and aliasing header names
  are stripped; applications trust Traefik's fixed addresses.
- **mTLS endpoints**: a route can require a client certificate from its own CA
  (TLS 1.3 only, no domain fronting through other hosts), for machine APIs such as
  ip-valet's ([operations.md](operations.md#client-certificate-mtls-endpoints)).
- **Least privilege**: every long-running container has a read-only root
  filesystem, no capabilities and `no-new-privileges`; Traefik runs as uid 65532;
  each Docker API client gets its own socket proxy allowing only the read-only
  calls it makes; internal networks have no route out.
- **Bounded**: container logs rotate, CrowdSec's database keeps 5000 alerts for 7
  days at most, and every service has memory and process limits.

[`tests/ingress/smoke-test.sh`](../tests/ingress/smoke-test.sh) checks
this with the real images, all but the certificate, on every pull request that
changes a stack.

## Where its settings are

| Path | What it is |
| --- | --- |
| `stacks/ingress/compose.yaml` | The stack. Traefik's static configuration is its `TRAEFIK_*` environment |
| `stacks/ingress/overlays/` | The wildcard certificate, which both VMs with an ingress turn on |
| `stacks/ingress/traefik/dynamic/` | TLS options and middlewares |
| `stacks/ingress/crowdsec/` | What CrowdSec reads, and its settings |
| `hosts/<vm>/stacks.nix` | What differs per VM, under `cloud.stacks.ingress`: the `.env` (`env`), and the VM's own files (`files`) |
| `stacks/authentik/ingress/` | authentik's VM only: bans for failed sign-ins |
| `stacks/ip-valet/ingress/` | ip-valet's VM only: the networks Traefik shares with ip-valet |

What only one VM needs is kept out of `stacks/ingress`: any change there, even to
a comment, recreates Traefik and CrowdSec on every VM, and every site is down
for a moment.
