# Headscale

[Headscale](https://headscale.net) runs a private network of Tailscale clients
without Tailscale's own servers: the devices sign in here, learn of each other
here, and then talk to each other directly, encrypted between them. It is a NixOS
service on its own VM (`hosts/headscale/`), at `https://headscale.holderhub.net`.

- **Names.** A device is `<device>.tailnet.holderhub.net` to the others. Those
  names exist inside the network only. Devices keep their own DNS servers for
  everything else.
- **Relays.** Where two devices find no direct way, one of Tailscale's public relays
  passes their encrypted traffic on. This VM never does: it would count against the
  VM's traffic allowance. Headscale fetches the list of relays from Tailscale when it
  starts, and does not start without it.
  `tailscale status` on a device says `direct` or `relay` for each one it talks to.
- **Access** is by group, and blocked unless a rule allows it
  ([Who reaches what](#who-reaches-what)).
- **When it is down**, connected devices stay connected to each other, but none can
  join, and changes do not reach them.

`sudo headscale` on the VM (`ssh admin@headscale.holderhub.net`) manages it.

## authentik

People sign in through authentik, and only members of its group `Headscale` may,
or of a group below it. Upper and lower case count.
Set up once, in authentik's admin interface:

1. **Directory → Groups:** a group `Headscale`, with you in it or in a child group
   of it.
2. **Applications → Applications → New Application:** name `Headscale`, slug
   `headscale`; provider type OAuth2/OpenID; client type *Confidential*; the client ID
   it generates goes into `hosts/headscale/headscale.nix`; redirect URI, *Strict*,
   `https://headscale.holderhub.net/oidc/callback`; any signing key; no encryption
   key. Under *Advanced protocol settings*, replace authentik's
   own `profile` mapping in the selected scopes with
   `profile-including-group-heirarchy`. Its client secret is
   `headscale-oidc-client-secret` in `secrets/headscale.yaml`.

authentik's own mapping names only the groups a person is in directly, so Headscale
would refuse members of the child groups. The other one (*Customization → Property
Mappings*) is the same, but for this line:

```python
"groups": [group.name for group in request.user.all_groups()],
```

Headscale asks authentik for its settings only when it starts. If authentik does not
answer then, Headscale runs without it, and a new device's sign-in page shows a
command instead. Once authentik is back:

```bash
sudo systemctl restart headscale
```

## Who reaches what

`secrets/headscale-policy.hujson` holds the groups, their members and what each
group may reach. It is encrypted, because this repository is public: anyone sees
that it changed, and nothing of what is in it. In `nixos/`:

```bash
nix shell nixpkgs#sops -c sops secrets/headscale-policy.hujson
```

Then commit and merge. The VM applies it within minutes, and no device is
disconnected.

- **People** are their authentik user names with an `@` at the end. A name nobody has
  signed in with yet does no harm: its rules start to count once that person joins.
- **Everyone** is `autogroup:member`: the devices of all who signed in, for which
  authentik's group `Headscale` is enough. What they may reach needs no list of
  names, so a new person needs no change here. Only those who get more are in a
  group.
- **Groups here are not authentik's.** authentik's group `Headscale` decides who may
  sign in, this file what they then reach. To take someone out, change both, and
  `sudo headscale nodes delete --identifier <id>` for each of their devices.
- **Servers** get a tag, such as `tag:shared`, and with it belong to no person. A key
  made with `sudo headscale preauthkeys create --tags tag:shared` gives a new device
  that tag.
- **A network behind a device** needs a rule of its own, with its addresses as `dst`:
  `*` is the devices alone.
- **A mistake** in the file sends a Pushover, and the last rules stay in force. Correct it
  the same day: Headscale does not start with a broken file, and the nightly run
  restarts it.

The syntax is Tailscale's: [grants](https://tailscale.com/docs/reference/syntax/grants),
[examples](https://tailscale.com/docs/reference/examples/grants). A `tests` section
in the file can say who must and must not reach what: a change that breaks one
is refused like a mistake. So is one that names a person who has no device yet.

GitHub cannot show what changed. Git on your workstation can, once told how:

```bash
git config diff.sops.textconv "nix shell nixpkgs#sops -c sops decrypt"
```

## The services' names

Devices open the services on Nexus at their usual names, such as
`https://tv.holderhub.net`, wherever they are: Headscale tells them that these names
are Nexus, at its address in this network. Everyone else asks DNS as before.
`secrets/headscale-services.json` lists the names, without `.holderhub.net`, encrypted
like the rules. In `nixos/`:

```bash
nix shell nixpkgs#sops -c sops secrets/headscale-services.json
```

```json
{
  "addresses": ["100.64.0.1", "fd7a:115c:a1e0::1"],
  "names": ["tv", "read"]
}
```

- **`addresses`** are what `tailscale ip` prints on Nexus. They change if Nexus joins
  anew.
- **A name here opens nothing.** The rules decide who reaches Nexus and which service
  it opens; a name without a rule gets a refusal.
- **A mistake** in the file sends a Pushover, and the last names stay in force until
  Headscale restarts, at the latest in the nightly run. Then there are none.
- **On Linux,** a device finds the names only with `--accept-dns`, which is the default.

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
