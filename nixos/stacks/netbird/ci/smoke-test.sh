#!/usr/bin/env bash
# Starts NetBird exactly as deployed, behind the real ingress, sets it up with
# setup.sh, and lets two devices join and talk. What only that shows:
#
# - the ingress passes the devices' gRPC streams on, and keeps them open past
#   the 60 seconds at which it cuts other requests;
# - nobody can set NetBird up from outside, and setup.sh can;
# - after it, no device reaches another until a rule says so.
#
# CI only. It creates /srv/secrets and /srv/netbird with throwaway values, and
# removes the stacks and those directories at the end: never run it on a VM.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
cd "$here"

host=netbird.holderhub.net

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok:   $*"; }

[ "${CI:-}" = "true" ] || fail "CI only: set CI=true on a disposable machine, never on a VM"
[ ! -e /srv/secrets ] || fail "/srv/secrets exists: refusing to touch a real host"
[ ! -e /srv/netbird ] || fail "/srv/netbird exists: refusing to touch a real host"

sudo() { if [ "$(id -u)" -eq 0 ]; then "$@"; else command sudo "$@"; fi; }

work=$(mktemp -d)
cp -R ../ingress "$work/ingress"
mkdir -p "$work/ingress/traefik/client-ca"
DOCKER_GID=$(getent group docker | cut -d: -f3)
export DOCKER_GID
# As hosts/headscale/stacks.nix sets it.
export READ_TIMEOUT=0s
SMOKE_HOST_GATEWAY=$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}')
export SMOKE_HOST_GATEWAY
ingress=(docker compose --project-directory "$work/ingress" -f "$work/ingress/compose.yaml" -f "$here/ci/compose.ingress.yaml")

cleanup() {
  local status=$?
  if [ "$status" -ne 0 ]; then
    docker compose ps -a || true
    docker compose logs --no-color --tail 100 || true
    "${ingress[@]}" logs --no-color --tail 60 || true
    docker logs --tail 40 netbird-smoke-laptop || true
  fi
  docker rm -f netbird-smoke-laptop netbird-smoke-server netbird-smoke-authentik >/dev/null 2>&1 || true
  docker compose down --remove-orphans >/dev/null 2>&1 || true
  "${ingress[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
  sudo rm -rf /srv/netbird /srv/secrets "$work"
  exit "$status"
}
trap cleanup EXIT

# --- the host, as hosts/headscale leaves it -----------------------------------
sudo install -d -m 0700 -o "$(id -u)" -g "$(id -g)" /srv/secrets
sudo install -d -m 0700 -o 1502 -g 1502 /srv/netbird
(
  umask 077
  {
    echo "NB_AUTH_SECRET=$(openssl rand -hex 32)"
    echo "NB_STORE_ENCRYPTION_KEY=$(openssl rand -base64 32)"
    echo "NB_IDP_SESSION_COOKIE_ENCRYPTION_KEY=$(openssl rand -hex 16)"
  } > /srv/secrets/netbird.env
)

# In place of Let's Encrypt's certificate.
certdir=$work/ingress/traefik/dynamic/ci-test.local
mkdir "$certdir"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj "/CN=$host" \
  -addext "subjectAltName=DNS:$host,DNS:authentik.test" -keyout "$certdir/key.pem" -out "$certdir/cert.pem" 2>/dev/null
chmod 0644 "$certdir/key.pem" # read by Traefik's uid in the container
cat > "$certdir/certificate.yaml" <<'EOF'
tls:
  certificates:
    - certFile: /etc/traefik/dynamic/ci-test.local/cert.pem
      keyFile: /etc/traefik/dynamic/ci-test.local/key.pem
EOF

export SMOKE_CERT=$certdir/cert.pem
export COMPOSE_FILE=compose.yml:ci/compose.smoke.yaml
client_image=$(docker compose --profile device config --no-env-resolution --format json | jq -r .services.device.image)

# --- start ---------------------------------------------------------------------
"${ingress[@]}" up -d --wait --wait-timeout 600
docker compose up -d --wait --wait-timeout 300
pass "every service healthy"

for svc in server dashboard; do
  c=netbird-$svc-1
  status=$(docker exec "$c" cat /proc/1/status)
  grep -qE '^CapEff:[[:space:]]+0+$' <<<"$status" || fail "$svc: main process has capabilities"
  ! grep -qE '^Uid:[[:space:]]+0[[:space:]]' <<<"$status" || fail "$svc: runs as root"
  [ -z "$(docker port "$c")" ] || fail "$svc: publishes ports"
done
pass "no root, no capabilities, no published ports"

# Straight to the published port, never through a proxy from the environment.
c() { curl -sS --noproxy '*' --max-time 15 --resolve "$host:443:127.0.0.1" --cacert "$certdir/cert.pem" "$@"; }
status() { c -o /dev/null -w '%{http_code}' "$@" || true; }

# Traefik finds the two containers one after the other.
for _ in $(seq 1 30); do
  [ "$(status "https://$host/") $(status "https://$host/oauth2/.well-known/openid-configuration")" = "200 200" ] && break
  sleep 2
done
[ "$(status "https://$host/")" = 200 ] || fail "the dashboard does not answer"
pages=$(docker exec netbird-dashboard-1 cat /usr/share/nginx/html/OidcTrustedDomains.js)
grep -q "https://$host" <<<"$pages" || fail "the dashboard did not take its settings"
[ "$(c "https://$host/oauth2/.well-known/openid-configuration" | jq -r .issuer)" = "https://$host/oauth2" ] ||
  fail "the sign-in service does not answer"
[ "$(status "https://$host/api/users")" = 401 ] || fail "the API answers without a token"
pass "the dashboard, the sign-in and the API answer through the ingress"

# --- setup -----------------------------------------------------------------------
owner='{"email":"intruder@example.com","password":"intruder-password","name":"Intruder"}'
for path in /api/setup /api/setup/ /api//setup /api/./setup /api/%73etup /API/setup; do
  code=$(status --path-as-is -X POST -H 'Content-Type: application/json' -d "$owner" "https://$host$path")
  [[ $code != 2* ]] || fail "POST $path answers $code"
done
[ "$(c "https://$host/api/instance" | jq .setup_required)" = true ] || fail "somebody set NetBird up from outside"
pass "nobody can set it up from outside"

# Stands in for authentik: NetBird asks it for its settings when it is added.
issuer=https://authentik.test/application/o/netbird/
mkdir -p "$work/authentik/application/o/netbird/.well-known"
jq -n --arg i "$issuer" '{issuer: $i, authorization_endpoint: ($i + "authorize"), token_endpoint: ($i + "token"), jwks_uri: ($i + "jwks")}' \
  > "$work/authentik/application/o/netbird/.well-known/openid-configuration"
chmod -R a+rX "$work"
docker run -d --name netbird-smoke-authentik --network edge -v "$work/authentik:/usr/share/nginx/html:ro" \
  -l traefik.enable=true -l 'traefik.http.routers.authentik.rule=Host(`authentik.test`)' \
  -l traefik.http.services.authentik.loadbalancer.server.port=8080 \
  --entrypoint /usr/sbin/nginx "$(docker inspect -f '{{.Config.Image}}' netbird-dashboard-1)" \
  -e /dev/stderr -g 'pid /tmp/nginx.pid;' >/dev/null
echo "127.0.0.1 authentik.test" | sudo tee -a /etc/hosts >/dev/null
for _ in $(seq 1 30); do
  [ "$(status --resolve authentik.test:443:127.0.0.1 "${issuer}.well-known/openid-configuration")" = 200 ] && break
  sleep 1
done

password=$(openssl rand -hex 16)
answers=(NETBIRD_OIDC_ISSUER="$issuer" owner_email=owner@example.com owner_name=Owner owner_password="$password"
  client_id=smoke client_secret=smoke CURL_CA_BUNDLE="$certdir/cert.pem" no_proxy='*' NO_PROXY='*')
env "${answers[@]}" ./setup.sh
if env "${answers[@]}" ./setup.sh; then fail "setup.sh ran twice"; fi
pass "setup.sh sets it up, once"

# --- the owner signs in ------------------------------------------------------------
# As the dashboard has a browser do it.
verifier=$(openssl rand -hex 32)
challenge=$(printf %s "$verifier" | openssl dgst -sha256 -binary | base64 | tr '+/' '-_' | tr -d '=')
redirect=https://$host/nb-auth
jar=$work/cookies
form=$(c -L -b "$jar" -c "$jar" -o /dev/null -w '%{url_effective}' -G "https://$host/oauth2/auth/local" \
  -d client_id=netbird-dashboard -d response_type=code -d state=smoke -d code_challenge_method=S256 \
  --data-urlencode "code_challenge=$challenge" --data-urlencode "redirect_uri=$redirect" \
  --data-urlencode "scope=openid profile email groups")
code=$(c -L -b "$jar" -c "$jar" -o /dev/null -w '%{url_effective}' "$form" \
  --data-urlencode "login=owner@example.com" --data-urlencode "password=$password" | sed -n 's/.*[?&]code=\([^&]*\).*/\1/p')
[ -n "$code" ] || fail "the owner's sign-in gives no code (its form: $form)"
token=$(c "https://$host/oauth2/token" -d grant_type=authorization_code -d client_id=netbird-dashboard \
  --data-urlencode "code=$code" --data-urlencode "code_verifier=$verifier" --data-urlencode "redirect_uri=$redirect" |
  jq -er .access_token) || fail "no token for the owner"
api() { # api <method> <path> [body]
  c --fail-with-body -X "$1" -H "Authorization: Bearer $token" -H 'Content-Type: application/json' ${3:+-d "$3"} "https://$host/api$2"
}
[ "$(api GET /users/current | jq -r .role)" = owner ] || fail "the owner is not the owner"
pass "the owner signs in with the password"

[ "$(api GET /policies)" = "[]" ] || fail "a rule is left"
api GET /accounts | jq -e '.[0].settings | .network_range == "100.90.0.0/16" and .network_range_v6 == "fdd8:5b40:51be::/64"
  and .peer_login_expiration == 15552000 and .jwt_groups_enabled and .jwt_groups_claim_name == "groups"' >/dev/null ||
  fail "the settings are not setup.sh's"
api GET /identity-providers | jq -e 'length == 1 and .[0].name == "authentik"' >/dev/null || fail "authentik is not there"
api GET "/users/$(api GET /users/current | jq -r .id)/tokens" | jq -e '. // [] | length == 0' >/dev/null || fail "setup.sh left its token"
pass "no rule, the network's settings, authentik, and no token left"

# --- two devices -----------------------------------------------------------------------
group() { api POST /groups "{\"name\":\"$1\"}" | jq -r .id; }
laptops=$(group laptops)
servers=$(group servers)
join() { # join <device> <group>
  local key
  key=$(api POST /setup-keys "{\"name\":\"$1\",\"type\":\"one-off\",\"expires_in\":86400,\"usage_limit\":1,\"auto_groups\":[\"$2\"]}" | jq -r .key)
  # They reach each other on Docker's default network, and NetBird through the
  # published port, like devices anywhere.
  docker run -d --name "netbird-smoke-$1" --hostname "$1" --add-host "$host:host-gateway" \
    --cap-add NET_ADMIN --device /dev/net/tun -v "$certdir/cert.pem:/ca.pem:ro" -e SSL_CERT_FILE=/ca.pem \
    -e NB_MANAGEMENT_URL="https://$host" -e NB_SETUP_KEY="$key" "$client_image" >/dev/null
}
join laptop "$laptops"
join server "$servers"

peers() { api GET /peers | jq -r --arg name "$1" '.[] | select(.hostname == $name) | .ip'; }
for _ in $(seq 1 30); do [ -n "$(peers laptop)" ] && [ -n "$(peers server)" ] && break; sleep 1; done
laptop=$(peers laptop)
server=$(peers server)
[[ $laptop == 100.90.* && $server == 100.90.* ]] || fail "the devices did not join: laptop '$laptop', server '$server'"
state() { docker exec "netbird-smoke-$1" netbird status --json 2>/dev/null; }
connected() { state "$1" | jq -e '.management.connected and .signal.connected' >/dev/null; }
for _ in $(seq 1 30); do connected laptop && connected server && break; sleep 1; done
if ! { connected laptop && connected server; }; then fail "the devices are not connected to the server: $(state laptop)"; fi
since=$SECONDS
pass "two devices joined, and are connected through the ingress ($laptop, $server)"

reaches() { docker exec "netbird-smoke-$1" ping -c 1 -W 2 "$2" >/dev/null 2>&1; }
! reaches laptop "$server" || fail "the laptop reaches the server without a rule"
api POST /policies "$(jq -nc --arg from "$laptops" --arg to "$servers" '
  {name: "laptops to servers", enabled: true, rules: [{name: "laptops to servers", enabled: true, action: "accept",
   protocol: "all", bidirectional: false, sources: [$from], destinations: [$to]}]}')" >/dev/null
for _ in $(seq 1 30); do reaches laptop "$server" && break; sleep 1; done
reaches laptop "$server" || fail "the laptop does not reach the server with a rule"
pass "the laptop reaches the server once a rule says so, and not before"

# --- the streams stay open ------------------------------------------------------------
# Traefik would cut them after 60 seconds.
sleep $((since + 80 > SECONDS ? since + 80 - SECONDS : 0))
for device in laptop server; do
  connected "$device" || fail "$device lost the server"
  logs=$(docker logs "netbird-smoke-$device" 2>&1)
  ! grep -iE 'disconnected from the (management|signal)' <<<"$logs" || fail "$device lost a stream"
done
pass "the devices' streams stay open"
