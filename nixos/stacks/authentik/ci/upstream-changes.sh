#!/usr/bin/env bash
# For an update of authentik: what changed in the compose file authentik
# publishes, between the version compose.yml had at another revision and the
# one it has now. compose.yml is adapted from that file (README.md,
# "Differences from upstream"), so a change there may have to be made here.
#
#   ci/upstream-changes.sh <git revision to compare with>
#
# Prints Markdown, for the job's summary.
set -euo pipefail
cd "$(dirname "$0")/.."

# The authentik version in the compose file on standard input.
version() { grep -m1 -oP 'ghcr\.io/goauthentik/server:\K[0-9][^@[:space:]"]*'; }

new=$(version <compose.yml)
if ! before=$(git show "$1:./compose.yml" 2>/dev/null); then
  echo "authentik $new: compose.yml is new here."
  exit 0
fi
old=$(version <<<"$before")
if [ "$old" = "$new" ]; then
  echo "authentik stays at $new."
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for v in "$old" "$new"; do
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --retry 3 --max-time 60 --output "$work/$v.yml" \
    "https://raw.githubusercontent.com/goauthentik/authentik/version/$v/lifecycle/container/compose.yml"
done
# The version itself changes in every release.
sed -i 's/AUTHENTIK_TAG:-[^}]*/AUTHENTIK_TAG:-<version>/' "$work/$old.yml" "$work/$new.yml"

if changes=$(diff -u --label "$old" --label "$new" "$work/$old.yml" "$work/$new.yml"); then
  echo "authentik $old to $new: its own compose file did not change."
else
  echo "authentik $old to $new: its own compose file changed. Port what applies to compose.yml."
  cat <<REPORT

~~~~diff
$changes
~~~~
REPORT
fi
