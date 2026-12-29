# Operating the ingress

What it is: [ingress.md](ingress.md). Commands run on a VM (`ssh
admin@auth.holderhub.net` or `admin@bytebandit.holderhub.net`).

**Changing it** is a pull request here, like everything else on a VM: its files
are in the Nix store, read-only, and a merge deploys them. Image updates come as
Renovate's pull requests. Either recreates Traefik and CrowdSec, and every site
on the VM is down for a moment.

`sudo systemctl restart stack-ingress` starts it with new containers. The stacks
behind it keep running.

## Verifying

```bash
sudo docker ps --filter name=ingress-
```

Four containers, all `healthy`.

```bash
sudo docker exec ingress-crowdsec-1 cscli bouncers list
```

One `traefik` entry with a recent *Last API pull*: the bouncer authenticates.

```bash
sudo docker exec ingress-crowdsec-1 cscli metrics show acquisition appsec-engine
```

`docker:/ingress-traefik-1` must show lines **parsed**, not only read: read
without parsed means the access log is not understood and nothing will ever be
banned. Some unparsed lines are normal: Traefik's own log shares the stream.
`traefik-appsec` shows the requests the WAF inspected and blocked.

The WAF: a request for `/.env` on any site answers 403.

[`tests/ingress/smoke-test.sh`](../tests/ingress/smoke-test.sh) makes the same
checks, and many more, in CI.

## Logs

Every container logs to stdout, and so to the VM's journal, 2 GB at most
(`journalctl CONTAINER_NAME=ingress-traefik-1`). They also go to Grafana on Nexus
([Logs and metrics](../README.md#logs-and-metrics)). Traefik's access log is JSON, one line per request,
alongside its own log:

```bash
sudo docker logs --since 1h ingress-traefik-1 2>&1 | jq -Rc 'fromjson? | select(.RequestHost) | {StartUTC, ClientHost, RequestHost, RequestPath, DownstreamStatus}'
```

## CrowdSec day to day

```bash
sudo docker exec ingress-crowdsec-1 cscli decisions list
```

```bash
sudo docker exec ingress-crowdsec-1 cscli alerts list
```

To lift a ban, or to test one with your own address for two minutes (decisions
reach Traefik within 15 s):

```bash
sudo docker exec ingress-crowdsec-1 cscli decisions delete --ip 203.0.113.7
```

```bash
sudo docker exec ingress-crowdsec-1 cscli decisions add --ip 203.0.113.7 --duration 2m
```

**Never ban an address** (a monitoring service, your home). The list is in
CrowdSec's database, on the data disk:

```bash
sudo docker exec ingress-crowdsec-1 cscli allowlists create trusted -d "never banned"
```

```bash
sudo docker exec ingress-crowdsec-1 cscli allowlists add trusted 203.0.113.7 -d "uptime monitor"
```

**AppSec false positive.** Find the rule in `cscli metrics show appsec-rule` or
`cscli alerts inspect <id>`. Then, narrowest first:

1. Report it to the CrowdSec hub, if the rule is plainly wrong.
2. Exclude only that host and path from AppSec with
   `crowdsecAppsecExcludedLocations` in
   [`traefik/dynamic/crowdsec.yaml`](../stacks/ingress/traefik/dynamic/crowdsec.yaml)
   (`app.example.com/api/upload`). IP bans still apply there, but the WAF no
   longer looks: keep entries narrow and bound to a host.

## How it fails

| Situation | Effect |
| --- | --- |
| CrowdSec down or restarting, under about 5 minutes | Traffic flows. Existing bans keep applying from the bouncer's cache; requests are not WAF-inspected. |
| CrowdSec unreachable for longer | Every request gets 403 until it is back. The IP bouncer fails closed after 20 missed pulls, so a broken CrowdSec cannot silently leave the sites unprotected. Change `updateMaxFailure` in `traefik/dynamic/crowdsec.yaml` to choose otherwise (`-1`: never block). |
| AppSec answers with an error | That request gets 403 (a payload that crashes the WAF must not pass). |
| Bouncer key not accepted by CrowdSec | Every request gets 403. See *Rotating the bouncer key*. |
| plugins.traefik.io unreachable when Traefik starts | Traefik downloads the plugin at every start. Without it, the entry point middlewares are missing and every router fails: sites answer 404 until Traefik restarts with the catalog reachable. A running Traefik is unaffected. |
| Let's Encrypt unreachable or rate-limited | Existing certificates keep working; Traefik renews them with a third of their lifetime left, so there is time. A new host name gets no certificate and no TLS handshake. |
| Docker updated, or restarted with `systemctl` | Every stack stops, and starts again once Docker is back. |
| Docker crashed | The containers keep running (`live-restore`); `socket-proxy-*` watch the socket and restart themselves. |

**Expected at every Traefik start**, one line:
`middleware "crowdsec@file" does not exist` for router `web-to-443@internal`.
Traefik builds its internal redirect router before the file provider has
loaded; it is rebuilt with the middleware a moment later.

## A VM's own Traefik configuration

For what labels cannot express (a route to something that is not a container on
the VM, a redirect), add a file to `traefik/dynamic/` through the VM's `files`
(`hosts/<vm>/stacks.nix`). Traefik renders these files as Go templates, comments
included: never write `{{` in them unless you mean it.

**One broken file breaks them all.** Traefik loads the directory as a single
configuration: if any file fails to parse, it rejects the whole directory,
including the `crowdsec` and `edge` middlewares the entry points require, and
every router fails. CI does not start Traefik with a VM's own files, so look at
`sudo docker logs ingress-traefik-1` right after such a merge.

## Client-certificate (mTLS) endpoints

An endpoint can accept only clients that present a certificate from its own
CA: Traefik refuses the TLS handshake otherwise, before any request exists.
ip-valet's API is the only one today
([its README](../stacks/ip-valet/README.md#client-certificates)).

**How it works.** For each name in `MTLS_CLIENT_CAS`,
[`traefik/dynamic/mtls.yaml`](../stacks/ingress/traefik/dynamic/mtls.yaml) defines a TLS
option `mtls-<name>` trusting only `traefik/client-ca/<name>.pem`. A router
opts in with the label `tls.options=mtls-<name>@file`. The option is TLS 1.3
only (TLS 1.2 would send the client certificate in clear), keeps strict SNI,
and requires the *clientAuth* key usage. A request whose Host is an mTLS
router but whose TLS session was opened for another name (another host on the
same wildcard, HTTP/2 connection reuse) gets 421 Misdirected Request: no
request reaches the router without a verified certificate. CrowdSec, the WAF
and the edge headers still apply behind the certificate. CI tests each of
these.

**There is no revocation.** Traefik checks no CRL and no OCSP: a client
certificate works until it expires, even if its key is stolen. Issue
certificates with the shortest lifetime you can renew (the commands below use
30 days), and keep a second, revocable credential per client in the
application: ip-valet's API keys can be revoked one by one. To cut off every
certificate at once, replace the CA.

### Setting up an endpoint

1. **Create the CA**, on your own machine, never on a VM. The key is encrypted
   with a passphrase you are asked for; keep it offline.

   ```bash
   openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 1825 -subj "/CN=ip-valet client CA" -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout ipvalet-ca.key -out ipvalet.pem
   ```

2. **Give the VM's ingress the CA certificate**, which is public: commit it as
   `hosts/<vm>/client-ca.pem`, and in `stacks.nix` there add it to the ingress's
   `files` as `traefik/client-ca/ipvalet.pem` and the name to its `env`:
   `MTLS_CLIENT_CAS=ipvalet` (space-separated for several endpoints).
3. **Opt the router in** in the application's labels:
   `traefik.http.routers.<name>.tls.options: mtls-ipvalet@file`.

### Issuing a client certificate

The client generates its key, which never leaves it, and sends you the
request:

```bash
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=unifi-worker-office" -keyout client.key -out client.csr
```

You sign it with the CA, for 30 days:

```bash
openssl x509 -req -in client.csr -CA ipvalet.pem -CAkey ipvalet-ca.key -set_serial "0x$(openssl rand -hex 16)" -days 30 -out client.pem -extfile <(printf '%s\n' basicConstraints=critical,CA:FALSE keyUsage=critical,digitalSignature extendedKeyUsage=clientAuth)
```

and the client checks it can connect:

```bash
curl --cert client.pem --key client.key https://ipvalet-api.holderhub.net/healthz
```

For lifetimes of hours instead of weeks, renewed automatically, run a small
CA service such as smallstep's `step-ca` instead of signing by hand; the
ingress only ever needs its root certificate.

### Rotating the CA

Append the new CA certificate to the file (it may hold several) and merge,
reissue every client certificate from the new CA, then remove the old certificate
from the file and merge again.

### When something is wrong

| Client sees | Meaning |
| --- | --- |
| `alert certificate required` | No certificate sent. |
| `alert unknown ca` | Certificate from another CA, or the CA file on the VM is not the one that signed it. |
| `alert certificate expired` | Time to issue a new one. |
| `alert bad certificate` | Certificate lacks the *clientAuth* extended key usage, or is otherwise invalid. |
| `alert protocol version` | Client limited to TLS 1.2 or older. |
| `421 Misdirected Request` | The connection was opened for another host name; the client must connect to the endpoint's own name. |
| Handshake fails for everyone, `building TLS config` in Traefik's log | The CA file is missing or unreadable. |
| `unknown TLS options: mtls-<name>@file` in Traefik's log | The name is not in `MTLS_CLIENT_CAS`, or is not lowercase letters, digits and hyphens. Only that router fails. |

## Rotating the bouncer key

The key is generated at first start into CrowdSec's data volume, beside the
database that holds its registration. To replace it, which also repairs a key
mismatch (every request answering 403, `invalid API key` in CrowdSec's log):

```bash
sudo docker exec ingress-crowdsec-1 cscli bouncers delete traefik
```

```bash
sudo rm /srv/docker/volumes/ingress_crowdsec-data/_data/traefik-bouncer/bouncer_key_traefik
```

```bash
sudo systemctl restart stack-ingress
```

The start generates a new key, CrowdSec registers it and Traefik reads it.

## State

On the data disk, under `/srv/docker/volumes`, and in the nightly backup:

| Volume | Holds | If it is lost |
| --- | --- | --- |
| `ingress_traefik-acme` | ACME account and certificates | Certificates are issued again. Fine occasionally; Let's Encrypt allows 5 identical certificates per week. |
| `ingress_crowdsec-data` | Decisions, alerts, allowlists, the bouncer key, its registration | Starts empty and registers a new key. Local bans and allowlists are lost; the community blocklist returns within minutes. |
| `ingress_crowdsec-config` | Hub items, machine credentials | Recreated at start. |

Restore `ingress_crowdsec-data` whole: the bouncer key and CrowdSec's database
belong together.

## Putting something in front of Traefik

The stack assumes clients connect to Traefik directly, so the address on the
connection is the client's.

- **A TCP load balancer that preserves the client address** (AWS NLB with
  instance targets, the default): nothing to change.
- **Anything that terminates HTTP** (Cloudflare proxied mode, an ALB, a CDN):
  every request arrives from the proxy's addresses. Unchanged, CrowdSec would
  ban the proxy and take every site down. Before switching, all at once: set
  the proxy's ranges in `TRAEFIK_ENTRYPOINTS_WEBSECURE_FORWARDEDHEADERS_TRUSTEDIPS`
  (an overlay), the same ranges in `forwardedHeadersTrustedIPs` in
  `traefik/dynamic/crowdsec.yaml`, remove that vendor's client-address header
  from the `edge` middleware's list if you want applications to read it, and
  make CrowdSec's log parsing use `X-Forwarded-For` rather than `ClientHost`.
  This is a design change, not a setting; test it in staging.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| TLS error / connection reset for a host | No certificate for that name. The Cloudflare token lacks *Zone / Zone / Read* or *Zone / DNS / Edit*, is limited to other addresses (a rebuilt VM has a new IPv6 address), or the name is two levels below the wildcard. `sudo docker logs ingress-traefik-1 2>&1 \| grep -i acme`. |
| 404 | No router matches: `traefik.enable` missing, a typo in `Host(...)`, or the container is not running, or not healthy yet. |
| 502 or 504 | Router found, container unreachable: not on `edge`, wrong port label, or the application is down. |
| 403 everywhere | You are banned (`cscli decisions list`), CrowdSec has been unreachable for over 5 minutes, or the bouncer key does not match. |
| 403 on one request type | AppSec blocked it: `cscli metrics show appsec-rule`. |
| Pool overlaps with other one on this address space | Another Docker network uses `172.30.255.0/24`, `172.30.254.0/28` or a subnet from the VM's `compose.override.yaml`: give that network another. |
| An application on its own network gets 502 or 504 | Its `traefik.docker.network` label is missing, so Traefik tries `edge`; or the network is missing from the VM's `compose.override.yaml`, or that file from `COMPOSE_FILE`. |
