#!/usr/bin/env bash
# Static checks of compose.yml: what porting an upstream change could undo.
# Takes seconds, starts nothing and reads no secret. ci/smoke-test.sh checks the
# running containers.
# The filters below are jq programs: their $names are jq variables.
# shellcheck disable=SC2016
set -euo pipefail
cd "$(dirname "$0")/.."

status=0
check() { # <what must hold> <jq filter printing each offender>
  local what=$1 filter=$2 offenders
  offenders=$(jq -r "$filter" <<<"$config")
  if [ -n "$offenders" ]; then
    echo "FAIL: $what. Offending:"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$offenders"
    status=1
  else
    echo "ok:   $what"
  fi
}

config=$(docker compose -f compose.yml config --no-env-resolution --no-interpolate --format json)
echo "ok:   compose.yml is valid"

check "no published ports" \
  '.services | to_entries[] | select(.value.ports) | .key'
check "state under /srv/netbird only, and no Docker socket" \
  '.services | to_entries[] | .key as $svc | .value.volumes[]?
   | select(.source != "/srv/netbird" and (.target != "/etc/netbird/config.yaml")) | "\($svc): \(.source // .type)"'
check "every capability dropped, and no way to new ones" \
  '.services | to_entries[] | select(((.value.cap_drop // []) | index("ALL") | not)
   or ((.value.security_opt // []) | index("no-new-privileges:true") | not) or .value.privileged == true) | .key'
check "the server is not root, and its root filesystem is read-only" \
  '.services.server | select(.user != "1502:1502" or .read_only != true) | "server"'
# Whoever calls it first owns the network.
check "the ingress does not pass /api/setup on" \
  '.services.server.labels["traefik.http.routers.netbird-api.rule"] | select(contains("!Path(`/api/setup`) && !PathPrefix(`/api/setup/`)") | not)'

exit "$status"
