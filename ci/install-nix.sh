#!/bin/bash
# Installs Nix on a GitHub runner, with Nix's own installer rather than an
# action: with cachix/install-nix-action no workflow here started, which is
# what GitHub does with an action the repository's settings do not allow. The
# installer comes in Nix's own tarball, which holds all it installs.
set -euo pipefail

# Renovate updates both (renovate.json): the hash is the tarball's.
version=2.36.1
sha256=f2e2db957cdd61d1553e1080e984044413cf46c714ce06ba2e2cc9b84297e678

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
name=nix-$version-x86_64-linux
curl -fsSL --proto '=https' --retry 5 -o "$work/nix.tar.xz" "https://releases.nixos.org/nix/nix-$version/$name.tar.xz"
echo "$sha256  $work/nix.tar.xz" | sha256sum --check --quiet
tar -xJf "$work/nix.tar.xz" -C "$work"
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
sh "$work/$name/install" --daemon --yes --no-channel-add --nix-extra-conf-file "$work/nix.conf" >"$work/log" 2>&1 || {
  cat "$work/log"
  exit 1
}
echo /nix/var/nix/profiles/default/bin >>"$GITHUB_PATH"
/nix/var/nix/profiles/default/bin/nix --version
