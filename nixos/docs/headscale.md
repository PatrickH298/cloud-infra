# Headscale

[Headscale](https://headscale.net) runs a private network of Tailscale clients
without Tailscale's own servers: the devices sign in here, learn of each other
here, and then talk to each other directly, encrypted between them. It is a NixOS
service on its own VM (`hosts/headscale/`), at `https://headscale.holderhub.net`.

- **Names.** A device is `<device>.tailnet.holderhub.net` to the others. Those
  names exist inside the network only. Devices keep their own DNS servers for
  everything else.
- **Relays.** Where two devices find no direct way, a relay passes their encrypted
  traffic on: this VM, or one of Tailscale's public ones, whichever is nearest. Headscale fetches the list
  of public ones from Tailscale when it starts, and does not start without it.
- **Who sees whom.** Every device reaches every other: there is no policy yet. One
  would go into `hosts/headscale/headscale.nix`
  (`services.headscale.settings.policy.path`). Write one before anyone else's
  devices join.
- **When it is down**, connected devices stay connected to each other, but none can
  join, and changes do not reach them.

`sudo headscale` on the VM (`ssh admin@headscale.holderhub.net`) manages it.

## authentik

People sign in through authentik, and only members of its group `headscale` may.
Set up once, in authentik's admin interface:

1. **Directory → Groups:** a group `headscale`, with you in it.
2. **Applications → Applications → New Application:** name `Headscale`, slug
   `headscale`; provider type OAuth2/OpenID; client type *Confidential*, client ID
   `headscale` in place of the generated one; redirect URI, *Strict*,
   `https://headscale.holderhub.net/oidc/callback`; any signing key; no encryption
   key. Its client secret is `headscale-oidc-client-secret` in
   `secrets/headscale.yaml`.

Headscale asks authentik for its settings only when it starts. If authentik does not
answer then, Headscale runs without it, and a new device's sign-in page shows a
command instead. Once authentik is back:

```bash
sudo systemctl restart headscale
```

## Adding a device

Install Tailscale's client, then:

```bash
sudo tailscale up --login-server https://headscale.holderhub.net
```

It prints a link that leads to authentik's sign-in. In the phone apps, the
server goes under the account menu's option for a custom or alternate server.

**Without authentik,** make a key on the VM, good for one device within an hour, and
add `--auth-key=<key>` to the command above. `users list` shows the user's id; before
anyone has signed in, `sudo headscale users create <name>` makes one:

```bash
sudo headscale users list
```

```bash
sudo headscale preauthkeys create --user <id>
```

## Reaching a whole network through a device

A device can offer the network it is in, such as the one at home (it must forward
IP packets):

```bash
sudo tailscale set --advertise-routes=<network>
```

Nothing uses it until it is approved on the VM:

```bash
sudo headscale nodes list-routes
```

```bash
sudo headscale nodes approve-routes --identifier <id> --routes <network>
```

## Its state

`/srv/headscale`: the database, Headscale's keys and its Let's Encrypt certificate.
The nightly run backs it up, with Headscale stopped for that time.
Without the keys and the database, every device has to join again.
