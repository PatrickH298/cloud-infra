#!/bin/bash
# Installs admin's SSH public keys from the cloud-infra repository
# (ssh/authorized_keys on main) into /etc/ssh/authorized_keys/admin, the only
# file sshd reads keys from (host-bootstrap's sshd configuration).
#
# Run by ssh-keys-sync.timer every 10 minutes. A download that fails, is
# empty, or holds a line sshd would not accept changes nothing: the keys
# already installed stay. So a broken commit cannot lock anyone out, but
# removing a key from the repository removes it here within minutes.
set -Eeuo pipefail
umask 022

readonly CONF=/etc/host/host.conf
readonly USER_NAME=admin
readonly DEST_DIR=/etc/ssh/authorized_keys
readonly DEST=$DEST_DIR/$USER_NAME
readonly MAX_BYTES=65536

log() { printf 'ssh-keys-sync: %s\n' "$*" >&2; }

# shellcheck source=/dev/null
. "$CONF"
[[ -n ${KEYS_URL:-} ]] || { log "KEYS_URL is not set in $CONF"; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! curl -fsS --proto '=https' --tlsv1.2 --max-time 60 --retry 3 --retry-delay 5 \
  --max-filesize "$MAX_BYTES" -o "$tmp/downloaded" "$KEYS_URL"; then
  log "could not download $KEYS_URL: keeping the installed keys"
  exit 1
fi

# Keys only: drop comments and blank lines, normalise line endings.
grep -vE '^[[:space:]]*(#|$)' "$tmp/downloaded" | tr -d '\r' >"$tmp/keys" || true
count=$(wc -l <"$tmp/keys")
if ((count == 0)); then
  log "$KEYS_URL holds no keys: keeping the installed keys"
  exit 1
fi

# Every line must be a key sshd accepts; ssh-keygen prints one fingerprint
# per key it understands.
if ! ssh-keygen -l -f "$tmp/keys" >"$tmp/fingerprints" 2>"$tmp/errors" \
  || (($(wc -l <"$tmp/fingerprints") != count)); then
  log "$KEYS_URL has a line that is not a valid public key: keeping the installed keys"
  sed 's/^/ssh-keygen: /' "$tmp/errors" >&2 || true
  exit 1
fi

{
  echo "# Managed by ssh-keys-sync from $KEYS_URL"
  echo "# Local changes are overwritten: change ssh/authorized_keys in cloud-infra instead."
  cat "$tmp/keys"
} >"$tmp/authorized_keys"

install -d -m 0755 "$DEST_DIR"
if [[ -f $DEST ]] && cmp -s "$tmp/authorized_keys" "$DEST"; then
  exit 0
fi
install -m 0644 -o root -g root "$tmp/authorized_keys" "$DEST.new"
mv -f "$DEST.new" "$DEST"
log "installed $count key(s) for $USER_NAME:"
sed 's/^/ssh-keys-sync:   /' "$tmp/fingerprints" >&2
