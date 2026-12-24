#!/bin/bash
# Installs Nix on a GitHub runner, with Nix's own installer rather than an
# action: with cachix/install-nix-action no workflow here started, which is
# what GitHub does with an action the repository's settings do not allow. The
# installer checks the hash of everything it downloads.
set -euo pipefail

version=2.34.6
sha256=bf6d12da4aeaae38ab509dc736df648597bcdee051046ea76d3d53d5b18fa54a

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL --proto '=https' --retry 5 -o "$work/install" "https://releases.nixos.org/nix/nix-$version/install"
echo "$sha256  $work/install" | sha256sum --check --quiet
cat >"$work/nix.conf" <<CONF
experimental-features = nix-command flakes
trusted-users = root $USER
CONF
# The VM test wants KVM, which the runners have but let only root use.
if [ -e /dev/kvm ]; then
  sudo chmod 0666 /dev/kvm
  echo "system-features = nixos-test benchmark big-parallel kvm" >>"$work/nix.conf"
fi
# The daemon builds in a sandbox, which Ubuntu denies to ordinary users.
sh "$work/install" --daemon --yes --no-channel-add --nix-extra-conf-file "$work/nix.conf" >"$work/log" 2>&1 || {
  cat "$work/log"
  exit 1
}
echo /nix/var/nix/profiles/default/bin >>"$GITHUB_PATH"
/nix/var/nix/profiles/default/bin/nix --version
