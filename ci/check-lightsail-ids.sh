#!/bin/bash
# Checks that the Lightsail blueprint and bundles in terraform/main.tf exist
# and are active in this region, before a plan that would only fail at apply
# time. Run from terraform/ after `terraform init`, with AWS credentials that
# may call lightsail:GetBlueprints and lightsail:GetBundles (the plan role).
set -euo pipefail

# terraform console prints the JSON as a quoted string; jq unquotes it.
ids=$(terraform console <<<'jsonencode({blueprint = local.blueprint_id, bundles = distinct([for v in local.vms : v.bundle_id])})' | jq -r .)
blueprint=$(jq -r .blueprint <<<"$ids")
mapfile -t bundles < <(jq -r '.bundles[]' <<<"$ids")
failed=0

blueprints=$(aws lightsail get-blueprints --no-include-inactive --output json)
if jq -e --arg id "$blueprint" '.blueprints[] | select(.blueprintId == $id and .isActive and .platform == "LINUX_UNIX")' <<<"$blueprints" >/dev/null; then
  jq -r --arg id "$blueprint" '.blueprints[] | select(.blueprintId == $id) | "blueprint \(.blueprintId): \(.name) \(.version)"' <<<"$blueprints"
else
  echo "::error::Lightsail blueprint \"$blueprint\" does not exist or is inactive. Debian blueprints here:"
  jq -r '.blueprints[] | select(.isActive and .platform == "LINUX_UNIX" and (.blueprintId | startswith("debian"))) | "  \(.blueprintId): \(.name) \(.version)"' <<<"$blueprints"
  failed=1
fi

all_bundles=$(aws lightsail get-bundles --no-include-inactive --output json)
for bundle in "${bundles[@]}"; do
  # Dual stack: one public IPv4 address (IPv6-only bundles have none).
  if jq -e --arg id "$bundle" '.bundles[] | select(.bundleId == $id and .isActive and (.supportedPlatforms | index("LINUX_UNIX")) and (.publicIpv4AddressCount // 1) >= 1)' <<<"$all_bundles" >/dev/null; then
    jq -r --arg id "$bundle" '.bundles[] | select(.bundleId == $id) | "bundle \(.bundleId): \(.cpuCount) vCPU, \(.ramSizeInGb) GB RAM, \(.diskSizeInGb) GB disk, $\(.price)/month"' <<<"$all_bundles"
  else
    echo "::error::Lightsail bundle \"$bundle\" does not exist, is inactive, or has no IPv4 address. Dual-stack Linux bundles here:"
    jq -r '.bundles[] | select(.isActive and (.supportedPlatforms | index("LINUX_UNIX")) and (.publicIpv4AddressCount // 1) >= 1) | "  \(.bundleId): \(.cpuCount) vCPU, \(.ramSizeInGb) GB RAM, $\(.price)/month"' <<<"$all_bundles"
    failed=1
  fi
done

exit "$failed"
