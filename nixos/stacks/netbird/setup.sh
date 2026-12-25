#!/usr/bin/env bash
# Sets up a new, empty NetBird, once: `sudo netbird-setup` on the VM (README.md,
# "Setting up"). It asks for what it needs, and then:
#
# - makes the first account, the network's owner, which signs in with a
#   password: the way in when authentik is down;
# - deletes the rule NetBird starts with, which lets every device reach every
#   other. Nothing reaches anything until a rule in the dashboard allows it;
# - sets the network's addresses and how long a sign-in lasts;
# - adds authentik, for everyone else's sign-in, and takes their groups from it.
#
# It talks to the server's container itself: the ingress does not pass the setup
# on, or whoever came first could own the network.
#
# hosts/headscale/stacks.nix makes the command of it, and ci/smoke-test.sh runs
# it as it is. Both can answer the questions with the variables below.
set -euo pipefail

container=${NETBIRD_CONTAINER:-netbird-server-1}
issuer=${NETBIRD_OIDC_ISSUER:-https://auth.holderhub.net/application/o/netbird/}
# Fixed, because Nexus knows a NetBird device by them. Not where Headscale,
# which this replaced, began (100.64.0.0).
range4=100.90.0.0/16
range6=fdd8:5b40:51be::/64
# 180 days: the most NetBird takes. After that a device signs in again.
login_seconds=15552000

ask() { # ask <variable> <question>
  [ -n "${!1:-}" ] || read -rp "$2: " "$1"
  [ -n "${!1}" ] || { echo "Nothing entered." >&2; exit 1; }
}
ask_secret() { # the same, without showing it
  [ -n "${!1:-}" ] || { read -rsp "$2: " "$1"; echo; }
  [ -n "${!1}" ] || { echo "Nothing entered." >&2; exit 1; }
}

address=$(docker inspect -f '{{(index .NetworkSettings.Networks "edge").IPAddress}}' "$container")
api=http://$address:8080/api

if [ "$(curl -fsS --max-time 10 "$api/instance" | jq -r .setup_required)" != true ]; then
  echo "NetBird is set up already: https://netbird.holderhub.net" >&2
  exit 1
fi

# Before anything is made, so that a wrong address changes nothing.
if ! curl -fsS --max-time 10 "${issuer%/}/.well-known/openid-configuration" |
  jq -e --arg issuer "$issuer" '.issuer == $issuer' >/dev/null; then
  echo "authentik has no application at $issuer yet (README.md, \"authentik\")." >&2
  exit 1
fi

ask owner_email "The owner's email address"
ask owner_name "The owner's name"
ask_secret owner_password "A new password for the owner, 8 to 72 characters"
ask client_id "authentik's client ID"
ask_secret client_secret "authentik's client secret"

started=0
token=
finish() {
  local rc=$?
  if ((rc != 0 && started)); then
    cat >&2 <<'EOF'

Stopped half-way. No device has joined yet, so start over with an empty NetBird:
  sudo systemctl stop stack-netbird
  sudo rm -r /srv/netbird
  sudo systemctl start stack-netbird
  sudo netbird-setup
EOF
  fi
}
trap finish EXIT

# call <method> <path> [body]: secrets go through files that are pipes, never
# the command line, which every user of the VM can read.
call() {
  local method=$1 path=$2 body=${3:-} out
  local args=(-sS --fail-with-body --max-time 30 -X "$method" -H 'Content-Type: application/json')
  if ! out=$(curl "${args[@]}" -H @<(printf '%s' "${token:+Authorization: Token $token}") \
    --data-binary @<(printf '%s' "$body") "$api$path"); then
    echo "$method $path failed: $out" >&2
    return 1
  fi
  printf '%s' "$out"
}
# json <jq filter>: a body made of the exported variables, for the same reason.
json() { jq -nc "$1"; }
export owner_email owner_name owner_password client_id client_secret issuer range4 range6 login_seconds

echo "Making the owner's account"
token=$(call POST /setup "$(json '
  {email: env.owner_email, name: env.owner_name, password: env.owner_password, create_pat: true, pat_expire_in: 1}
')" | jq -er .personal_access_token)
started=1

echo "Deleting the rule that lets every device reach every other"
policies=$(call GET /policies | jq -r '.[].id')
for id in $policies; do call DELETE "/policies/$id" >/dev/null; done
call GET /policies | jq -e 'length == 0' >/dev/null

echo "Setting the network's addresses, the length of a sign-in, and groups from authentik"
account=$(call GET /accounts | jq -c '.[0]')
# People get in through authentik's application, which says who may, so nobody
# has to be approved here once more.
settings=$(jq -c '
  {settings: (.settings * {
    network_range: env.range4,
    network_range_v6: env.range6,
    peer_login_expiration_enabled: true,
    peer_login_expiration: (env.login_seconds | tonumber),
    jwt_groups_enabled: true,
    jwt_groups_claim_name: "groups",
    groups_propagation_enabled: true,
    extra: {user_approval_required: false}
  })}' <<<"$account")
call PUT "/accounts/$(jq -r .id <<<"$account")" "$settings" >/dev/null

echo "Adding authentik"
call POST /identity-providers "$(json '
  {type: "oidc", name: "authentik", issuer: env.issuer, client_id: env.client_id, client_secret: env.client_secret}
')" >/dev/null

# This script's own token: it would end tomorrow anyway.
me=$(call GET /users/current | jq -r .id)
for id in $(call GET "/users/$me/tokens" | jq -r '.[].id'); do
  call DELETE "/users/$me/tokens/$id" >/dev/null
done

started=0
echo "Done. Sign in with authentik at https://netbird.holderhub.net, then see README.md, \"Setting up\", for the rest."
