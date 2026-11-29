#!/bin/bash
# stack-sync: deploys this VM's Docker Compose stacks from their GitHub
# repositories, in place of doco-cd.
#
# This file runs from the VM's checkout of cloud-infra: the stack-sync
# command (a launcher host-bootstrap installs) fetches main, takes the lock
# and runs host/stack-sync.sh from there. So a change to this file applies on
# the next run, without rebuilding the VM, like a change to stacks.json.
#
# What runs on a VM is hosts/<role>/stacks.json in the cloud-infra repository
# (main), read on every run: adding a stack, changing a ref or a host file is
# a pull request there, never a rebuild. Each stack is a checkout of its
# repository's ref, plus files placed into the checkout from cloud-infra,
# from another stack's checkout, or as links to files on the data disk
# (secrets). stack-sync runs `docker compose up --wait` in the checkout when
# anything about it changed, or until a failed deployment succeeds.
#
# Usage (as root, through the launcher):
#   stack-sync run [--force]   fetch and deploy what changed (the timer runs this
#                              every 3 minutes); --force redeploys every stack
#   stack-sync status          what is deployed, and how the last run went
#   stack-sync pause [reason]  stop deploying until resumed, across reboots
#   stack-sync resume
#   stack-sync validate <stacks.json> [<cloud-infra checkout>]
#                              check a configuration file (CI runs this)
set -Eeuo pipefail
umask 022

readonly CONF=/etc/host/host.conf
readonly STATE=/var/lib/stack-sync
# The cloud-infra checkout this file runs from.
CONFIG_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
readonly CHECKOUTS=$STATE/checkouts
readonly RESULTS=$STATE/results
readonly PAUSED=$STATE/paused
readonly PRUNE_STAMP=$STATE/last-image-prune
readonly LOCK=/run/stack-sync.lock

export GIT_TERMINAL_PROMPT=0 HOME=${HOME:-/root}

log() { printf 'stack-sync: %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

STACKS_FILE=

# This host's settings, from Terraform (terraform/user_data.tf).
load_conf() {
  # shellcheck source=/dev/null
  [[ -r $CONF ]] && . "$CONF"
  : "${HOST_ROLE:?HOST_ROLE is not set in $CONF}"
  STACKS_FILE=$CONFIG_DIR/hosts/$HOST_ROLE/stacks.json
}

re_name='^[a-z0-9][a-z0-9-]{0,62}$'
re_repo='^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
re_ref='^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'
re_relpath='^[A-Za-z0-9._][A-Za-z0-9._/-]{0,254}$'
re_srvpath='^/srv/[A-Za-z0-9._][A-Za-z0-9._/-]{0,250}$'

# Field separator for jq output: unlike a tab, it is not whitespace, so read
# keeps empty fields.
readonly US=$'\x1f'

relpath_ok() { [[ $1 =~ $re_relpath && /$1/ != */../* && /$1/ != */./* && $1 != .git && $1 != .git/* ]]; }

# --- git -----------------------------------------------------------------------

# Brings <dir> to the tip of <ref> in <repo>; prints the commit.
git_sync() { # <dir> <repo> <ref>
  local dir=$1 repo=$2 ref=$3
  # Callers test the result, which turns off errexit in here: check each step.
  if [[ ! -d $dir/.git ]]; then
    rm -rf "$dir" && git init -q "$dir" && git -C "$dir" remote add origin "$repo" || return 1
  elif [[ $(git -C "$dir" remote get-url origin) != "$repo" ]]; then
    git -C "$dir" remote set-url origin "$repo" || return 1
  fi
  timeout 300 git -C "$dir" fetch -q --depth 1 --no-tags origin "$ref" || return 1
  git -C "$dir" -c advice.detachedHead=false checkout -q --force --detach FETCH_HEAD || return 1
  git -C "$dir" rev-parse HEAD
}

# --- results -------------------------------------------------------------------

result_get() { # <stack> <key>
  [[ -f $RESULTS/$1 ]] || return 0
  sed -n "s/^$2=//p" "$RESULTS/$1" | head -n1
}

result_set() { # <stack> key=value...
  local stack=$1 tmp
  shift
  install -d -m 0700 "$RESULTS"
  tmp=$(mktemp "$RESULTS/.$stack.XXXXXX")
  printf '%s\n' "$@" "time=$(date -Is)" >"$tmp"
  mv -f "$tmp" "$RESULTS/$stack"
}

# --- configuration -------------------------------------------------------------

validate_config() {
  local errors=0 name repo ref timeout path copy link src_stack src_path dotenv
  local -A seen=()
  jq -e '.stacks | type == "array" and length > 0' "$STACKS_FILE" >/dev/null 2>&1 \
    || { log "$STACKS_FILE: needs a non-empty \"stacks\" array"; return 1; }

  while IFS=$US read -r name repo ref timeout dotenv; do
    [[ $name =~ $re_name ]] || { log "stack \"$name\": invalid name"; errors=1; }
    [[ -z ${seen["s:$name"]:-} ]] || { log "stack \"$name\": listed twice"; errors=1; }
    seen["s:$name"]=1
    [[ $repo =~ $re_repo ]] || { log "stack $name: repo must be https://github.com/<owner>/<repo>"; errors=1; }
    [[ $ref =~ $re_ref && $ref != *..* ]] || { log "stack $name: invalid ref \"$ref\""; errors=1; }
    if ! [[ $timeout =~ ^[0-9]+$ ]] || ((timeout < 30 || timeout > 3600)); then
      log "stack $name: wait_timeout must be 30-3600 seconds"
      errors=1
    fi
    [[ -z $dotenv ]] || relpath_ok "$dotenv" || { log "stack $name: invalid dotenv path"; errors=1; }
  done < <(jq -r '.stacks[] | [.name // "", .repo // "", .ref // "main", (.wait_timeout // 600 | tostring), .dotenv // ""] | join("\u001f")' "$STACKS_FILE")

  while IFS=$US read -r name path copy link; do
    relpath_ok "$path" || { log "stack $name: invalid file path \"$path\""; errors=1; }
    if [[ -n $copy && -z $link ]]; then
      if [[ $copy =~ ^config:(.+)$ ]]; then
        relpath_ok "${BASH_REMATCH[1]}" || { log "stack $name: invalid source \"$copy\""; errors=1; }
      elif [[ $copy =~ ^stack:([^:]+):(.+)$ ]]; then
        src_stack=${BASH_REMATCH[1]} src_path=${BASH_REMATCH[2]}
        [[ -n ${seen["s:$src_stack"]:-} ]] || { log "stack $name: source \"$copy\" names an unknown stack"; errors=1; }
        relpath_ok "$src_path" || { log "stack $name: invalid source \"$copy\""; errors=1; }
      else
        log "stack $name: copy must be config:<path> or stack:<name>:<path>"
        errors=1
      fi
    elif [[ -n $link && -z $copy ]]; then
      [[ $link =~ $re_srvpath && /$link/ != */../* ]] || { log "stack $name: link must be a path under /srv"; errors=1; }
    else
      log "stack $name: file $path needs exactly one of copy or link"
      errors=1
    fi
  done < <(jq -r '.stacks[] | .name as $s | (.files // [])[] | [$s, .path // "", .copy // "", .link // ""] | join("\u001f")' "$STACKS_FILE")

  return "$errors"
}

stack_field() { # <stack> <jq expression relative to the stack>
  jq -r --arg s "$1" ".stacks[] | select(.name == \$s) | $2" "$STACKS_FILE"
}

# --- placing host files ----------------------------------------------------------

# Puts the stack's host files into its checkout and prints a manifest of
# everything that defines the deployment, for change detection. Returns 2
# when a linked host file does not exist yet. Called as a tested command, so
# errexit is off in here: each step checks its own result.
place_files() { # <stack> <dir> <commit>
  local stack=$1 dir=$2 commit=$3 dotenv gid path copy link src waiting=0
  printf 'commit %s\nentry %s\n' "$commit" "$(stack_field "$stack" '.' | jq -cS .)"

  dotenv=$(stack_field "$stack" '.dotenv // ""')
  if [[ -n $dotenv ]]; then
    [[ -f $CONFIG_DIR/$dotenv ]] || { log "$stack: dotenv $dotenv is not in cloud-infra"; return 1; }
    gid=$(getent group docker | cut -d: -f3)
    [[ -n $gid ]] || { log "$stack: no docker group on this host"; return 1; }
    {
      echo "# Written by stack-sync from cloud-infra $dotenv; DOCKER_GID is this host's."
      echo "DOCKER_GID=$gid"
      cat "$CONFIG_DIR/$dotenv"
    } >"$dir/.env.stack-sync" || return 1
    chmod 0600 "$dir/.env.stack-sync" && mv -f "$dir/.env.stack-sync" "$dir/.env" || return 1
    printf 'dotenv %s\n' "$(sha256sum <"$dir/.env" | cut -d' ' -f1)"
  fi

  while IFS=$US read -r path copy link; do
    install -d -m 0755 "$(dirname "$dir/$path")" || return 1
    if [[ -n $copy ]]; then
      if [[ $copy =~ ^config:(.+)$ ]]; then
        src=$CONFIG_DIR/${BASH_REMATCH[1]}
      else
        [[ $copy =~ ^stack:([^:]+):(.+)$ ]]
        src=$CHECKOUTS/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}
      fi
      [[ -f $src && ! -L $src ]] || { log "$stack: $copy does not exist"; return 1; }
      rm -rf "${dir:?}/${path:?}" && install -m 0644 "$src" "$dir/$path" || return 1
      printf 'file %s %s\n' "$path" "$(sha256sum <"$src" | cut -d' ' -f1)"
    else
      if [[ ! -e $link ]]; then
        log "$stack: waiting for $link (see cloud-infra README, first boot)"
        waiting=1
      fi
      if [[ $(readlink "$dir/$path" 2>/dev/null) != "$link" ]]; then
        rm -rf "${dir:?}/${path:?}" && ln -s "$link" "$dir/$path" || return 1
      fi
      printf 'link %s %s\n' "$path" "$link"
    fi
  done < <(stack_field "$stack" '(.files // [])[] | [.path, .copy // "", .link // ""] | join("\u001f")')

  ((waiting == 0)) || return 2
}

# --- deploying -------------------------------------------------------------------

project_running() { # <project>
  [[ -n $1 && -n $(docker ps -q --filter "label=com.docker.compose.project=$1" --filter status=running) ]]
}

deploy_stack() { # <stack> <force>
  local stack=$1 force=$2 dir=$CHECKOUTS/$1 commit manifest fingerprint rc=0 timeout project
  commit=$(git -C "$dir" rev-parse HEAD 2>/dev/null) || {
    result_set "$stack" "status=failed" "message=never fetched"
    return 1
  }
  manifest=$(place_files "$stack" "$dir" "$commit") || rc=$?
  if ((rc == 2)); then
    result_set "$stack" "status=waiting" "commit=$commit" "message=waiting for host files" \
      "deployed=$(result_get "$stack" deployed)" "fingerprint=$(result_get "$stack" fingerprint)" \
      "project=$(result_get "$stack" project)"
    return 1
  elif ((rc != 0)); then
    result_set "$stack" "status=failed" "commit=$commit" "message=could not place host files" \
      "deployed=$(result_get "$stack" deployed)" "fingerprint=$(result_get "$stack" fingerprint)" \
      "project=$(result_get "$stack" project)"
    return 1
  fi
  fingerprint=$(sha256sum <<<"$manifest" | cut -d' ' -f1)
  project=$(result_get "$stack" project)

  if [[ $force != 1 && $fingerprint == "$(result_get "$stack" fingerprint)" \
    && $(result_get "$stack" status) == ok ]] && project_running "$project"; then
    return 0
  fi

  timeout=$(stack_field "$stack" '.wait_timeout // 600')
  log "$stack: deploying ${commit:0:12}"
  if (cd "$dir" && docker compose up --detach --wait --wait-timeout "$timeout" \
    --remove-orphans --quiet-pull); then
    project=$(cd "$dir" && docker compose config --format json 2>/dev/null | jq -r '.name // empty') || true
    result_set "$stack" "status=ok" "commit=$commit" "deployed=$commit" \
      "fingerprint=$fingerprint" "project=$project" "message=deployed"
    log "$stack: deployed ${commit:0:12} (project $project)"
    DEPLOYED_ANY=1
  else
    result_set "$stack" "status=failed" "commit=$commit" "message=docker compose up failed" \
      "deployed=$(result_get "$stack" deployed)" "fingerprint=" "project=$project"
    log "$stack: deployment of ${commit:0:12} failed; retrying on the next run"
    return 1
  fi
}

prune_images() {
  # Docker never removes superseded images itself. Once a day, those unused
  # and older than a week (the ingress stack's operations guide).
  if [[ -z $(find "$PRUNE_STAMP" -mmin -1440 2>/dev/null) ]]; then
    docker image prune --all --force --filter until=168h >/dev/null \
      && touch "$PRUNE_STAMP" && log "pruned unused images older than a week"
  fi
}

cmd_run() {
  local force=0 failed=0 name repo ref
  [[ ${1:-} == --force ]] && force=1
  [[ $EUID -eq 0 ]] || die "run as root"
  install -d -m 0700 "$STATE" "$CHECKOUTS"
  # The launcher holds the lock while it fetches cloud-infra and runs this.
  if [[ ${STACK_SYNC_LOCKED:-} != 1 ]]; then
    exec 9>"$LOCK"
    flock -n 9 || { log "another run is in progress"; exit 0; }
  fi

  if [[ -f $PAUSED ]]; then
    log "paused ($(head -n1 "$PAUSED")): nothing deployed. Resume with: stack-sync resume"
    exit 0
  fi

  [[ -f $STACKS_FILE ]] || die "$STACKS_FILE is not in cloud-infra ($CONFIG_DIR)"
  validate_config || die "$STACKS_FILE is invalid: nothing deployed"

  # Fetch everything first: a stack may take files from another's checkout.
  while IFS=$US read -r name repo ref; do
    if ! git_sync "$CHECKOUTS/$name" "$repo" "$ref" >/dev/null; then
      log "WARNING: could not fetch $repo@$ref for $name; keeping the checkout as it is"
    fi
  done < <(jq -r '.stacks[] | [.name, .repo, .ref // "main"] | join("\u001f")' "$STACKS_FILE")

  DEPLOYED_ANY=0
  while read -r name; do
    deploy_stack "$name" "$force" || failed=1
  done < <(jq -r '.stacks[].name' "$STACKS_FILE")

  ((DEPLOYED_ANY == 0)) || prune_images || true
  return "$failed"
}

cmd_status() {
  local name ref
  printf 'host role:  %s\n' "$HOST_ROLE"
  if [[ -f $PAUSED ]]; then
    printf 'state:      PAUSED since %s\n' "$(head -n1 "$PAUSED")"
  else
    printf 'state:      active (timer: %s)\n' "$(systemctl is-active stack-sync.timer 2>/dev/null || true)"
  fi
  if [[ -d $CONFIG_DIR/.git ]]; then
    printf 'config:     %s@%s (%s)\n' "${CONFIG_REPO:-cloud-infra}" "${CONFIG_REF:-}" "$(git -C "$CONFIG_DIR" rev-parse --short=12 HEAD 2>/dev/null)"
  fi
  [[ -f $STACKS_FILE ]] || { echo "no configuration fetched yet"; return 0; }
  echo
  printf '%-12s %-8s %-13s %-13s %-8s %-25s %s\n' STACK REF FETCHED DEPLOYED STATUS "LAST RUN" MESSAGE
  while IFS=$US read -r name ref; do
    printf '%-12s %-8s %-13s %-13s %-8s %-25s %s\n' "$name" "$ref" \
      "$(git -C "$CHECKOUTS/$name" rev-parse --short=12 HEAD 2>/dev/null || echo -)" \
      "$(result_get "$name" deployed | cut -c1-12)" \
      "$(result_get "$name" status)" "$(result_get "$name" time)" "$(result_get "$name" message)"
  done < <(jq -r '.stacks[] | [.name, .ref // "main"] | join("\u001f")' "$STACKS_FILE")
  echo
  echo "Logs: journalctl -u stack-sync.service"
}

cmd_validate() { # <stacks.json> [<cloud-infra checkout>]
  local missing=0 f
  STACKS_FILE=${1:?usage: stack-sync validate <stacks.json> [<cloud-infra checkout>]}
  CONFIG_DIR=${2:-.}
  validate_config || die "$STACKS_FILE is invalid"
  # Files the configuration takes from cloud-infra must be there.
  while read -r f; do
    [[ -f $CONFIG_DIR/$f ]] || { log "$STACKS_FILE: $f is not in $CONFIG_DIR"; missing=1; }
  done < <(jq -r '.stacks[] | (.dotenv // empty), ((.files // [])[] | .copy // "" | select(startswith("config:")) | ltrimstr("config:"))' "$STACKS_FILE")
  ((missing == 0)) || die "$STACKS_FILE refers to missing files"
  log "$STACKS_FILE: valid"
}

case ${1:-run} in
  run) shift || true; load_conf; cmd_run "$@" ;;
  status) load_conf; cmd_status ;;
  validate) shift; cmd_validate "$@" ;;
  pause)
    [[ $EUID -eq 0 ]] || die "run as root"
    shift
    install -d -m 0700 "$STATE"
    printf '%s by %s: %s\n' "$(date -Is)" "${SUDO_USER:-root}" "${*:-no reason given}" >"$PAUSED"
    log "paused: no deployments until 'stack-sync resume' (running containers are untouched)"
    ;;
  resume)
    [[ $EUID -eq 0 ]] || die "run as root"
    rm -f "$PAUSED"
    log "resumed: the next run (within 3 minutes) deploys what changed; 'stack-sync run' deploys now"
    ;;
  -h | --help | help) sed -n '2,/^set -E/p' "$0" | sed '$d; s/^# \{0,1\}//' ;;
  *) die "unknown command \"$1\" (run, status, pause, resume, validate)" ;;
esac
