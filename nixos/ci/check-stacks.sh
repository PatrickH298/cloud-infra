#!/usr/bin/env bash
# Checks every stack as the VM runs it: the argument is the system's
# system.build.stacks (modules/stacks.nix), each stack's directory with its
# .env, files and links in place.
#
# - Compose accepts the files COMPOSE_FILE names, with that .env.
# - The project's name is the stack's: the VM passes it with --project-name,
#   and any other would start a second project beside the first.
# - Every image is pinned by tag and digest.
# - What a container mounts from the stack's directory is there, and what it
#   mounts or takes its environment from in /srv/secrets is what the stack's
#   configuration writes there.
# - External networks come from a stack this one starts after.
#
# Starts nothing and reads no secret. nix build .#checks.x86_64-linux.<vm>-stacks
# runs it.
set -euo pipefail

stacks=$1
status=0
fail() {
  echo "FAIL: $*"
  status=1
}

# Without the env files' contents: they are secrets, and on the VM alone.
config() { (cd "$stacks/$1" && docker compose config --no-env-resolution --format json); }

for dir in "$stacks"/*/; do
  name=$(basename "$dir")
  settings=$(jq --arg name "$name" '.[$name]' "$stacks/stacks.json")
  config=$(config "$name")

  project=$(jq -r .name <<<"$config")
  [ "$project" = "$name" ] || fail "$name: the compose file names its project $project"

  while read -r image; do
    fail "$name: $image is not pinned as tag@sha256:digest"
  done < <(jq -r '.services[].image | select(test("^[^@]+:[^@]+@sha256:[0-9a-f]{64}$") | not)' <<<"$config")

  # Bind mounts, env files, and the files of Compose secrets.
  while read -r source; do
    case $source in
      /srv/secrets/*)
        jq -e --arg path "$source" '(.dirs + .secrets) | index($path)' <<<"$settings" >/dev/null ||
          fail "$name reads $source, which its configuration does not write"
        ;;
      "$(realpath "$dir")"/* | "$dir"*)
        if [ -L "$source" ]; then
          target=$(readlink "$source")
          jq -e --arg path "$target" '.secrets | index($path)' <<<"$settings" >/dev/null ||
            fail "$name mounts $source, a link to $target, which its configuration does not write"
        else
          [ -e "$source" ] || fail "$name mounts $source, which is not in its directory"
        fi
        ;;
    esac
  done < <(jq -r '(.services[].volumes[]? | select(.type == "bind") | .source), (.services[].env_file[]?.path), (.secrets[]?.file // empty)' <<<"$config" | sort -u)

  while read -r network; do
    found=
    while read -r other; do
      jq -e --arg network "$network" 'any(.networks[]; .name == $network and .external != true)' \
        < <(config "$other") >/dev/null && found=1
    done < <(jq -r '.after[]' <<<"$settings")
    [ -n "$found" ] || fail "$name joins $network, which no stack it starts after creates"
  done < <(jq -r '.networks[]? | select(.external == true) | .name' <<<"$config")

  echo "checked $name"
done

exit "$status"
