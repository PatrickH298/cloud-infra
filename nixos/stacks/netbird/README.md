# NetBird

[NetBird](https://netbird.io) runs a private network between devices, wherever they
are: they sign in here, learn of each other here, and then talk to each other
directly, encrypted between them. The dashboard is
[netbird.holderhub.net](https://netbird.holderhub.net). It replaced Headscale in
December 2026, on the same VM, which Terraform still calls `headscale`.

- **Access** is by group, and nothing reaches anything unless a rule in the dashboard
  allows it. The groups are authentik's. The rules are not in this repository, which
  is public.
- **This VM relays nothing.** Where two devices find no direct way, the relay on Nexus
  passes their encrypted traffic on (`config.yaml`).
- **When it is down**, connected devices stay connected to each other, but none can
  join, and changes do not reach them.

| File | What it is |
| --- | --- |
| `compose.yml` | The server (management, signal, sign-in) and the dashboard, behind the [ingress](../../docs/ingress.md) |
| `config.yaml` | The server's settings, none of them secret |
| `setup.sh` | `sudo netbird-setup` on the VM: sets up an empty NetBird, once |
| `ci/` | Checks of the compose file, and a test with the real images and two devices |

Its state is `/srv/netbird`, which the nightly run backs up with NetBird stopped: the
devices, the groups, the rules and the accounts. Without it every device joins
again.

## authentik

Once, in authentik's admin interface:

1. **Directory → Groups:** a group `NetBird`, with you in it or in a child group of it.
2. **Applications → Applications → New Application:** name `NetBird`, slug `netbird`;
   provider type OAuth2/OpenID; client type *Confidential*; redirect URI, *Strict*,
   `https://netbird.holderhub.net/oauth2/callback`; any signing key; no encryption
   key. Under *Advanced protocol settings*, replace authentik's own `profile` mapping in
   the selected scopes with `profile-including-group-heirarchy`, or NetBird sees only
   the groups a person is in directly.
3. **Bind the group `NetBird`** to the application, so that only its members may sign
   in. NetBird itself lets in whoever authentik does.

Keep the client ID and the client secret for the next step.

## Setting up

Once, when NetBird is new and empty:

```bash
ssh -t admin@netbird.holderhub.net sudo netbird-setup
```

It asks for an owner's email address, name and a new password, which belongs in your
password manager: that account signs in without authentik, and is the way in when
authentik is down. Then for authentik's client ID and secret. It also deletes the
rule NetBird starts with, which lets every device reach every other. Nobody can do
this from outside: the ingress does not pass the setup on.

If the browser then finds no valid certificate, Let's Encrypt asked before the name
existed: `sudo systemctl restart stack-ingress` on the VM makes it try again.

Then, in the dashboard:

1. Sign in with authentik, and sign out again. That makes your own account.
2. Sign in as the owner, with the email address and password, and under **Team →
   Users** make your own account an admin.

## People, groups and rules

- **Someone new** signs in through authentik, and that is all. They reach nothing until
  a group of theirs is in a rule.
- **Groups come from authentik** when a person signs in, and stay as they were until the
  next time. To take someone's access away at once, block them under **Team → Users**.
- **A sign-in lasts 180 days** on a device, the most NetBird allows. Servers join with a
  setup key instead, and theirs does not end.
- **A rule for a person's own devices** needs a group for that person: nothing here means
  "whoever owns it".

## Secrets

In `secrets/headscale-netbird.yaml`, encrypted to the same keys as `headscale.yaml`:

| Secret | What |
| --- | --- |
| `netbird-relay-secret` | Shared with the relay on Nexus, which takes only devices that this server sent. Change both together |
| `netbird-store-key` | Encrypts parts of the database. Without it the database is of no use: never change it |
| `netbird-session-key` | Encrypts the sign-in service's cookies |

authentik's client secret is not here: `netbird-setup` puts it in the database.

## Checking a change

```bash
nix build .#checks.x86_64-linux.headscale-stacks
```

`ci/smoke-test.sh` starts the real images behind the real ingress and lets two devices
join and talk. A pull request that changes a stack runs it.

**Back to Headscale:** `/srv/headscale` is still on the data disk, so reverting the
pull request that brought NetBird brings Headscale back with its devices. Once NetBird
has run well for a while: `sudo rm -r /srv/headscale`.
