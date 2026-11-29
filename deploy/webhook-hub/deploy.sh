#!/usr/bin/env bash
# Deploys, re-creates or rolls back the webhook-hub application on the VPS.
# Run it as the normal user that owns the clone (not with sudo); it uses sudo
# only for docker. See ../README.md, "Updating" and "Rolling back".
#
#   deploy.sh                 pull main, build, start, check   (an update)
#   deploy.sh --recreate      new container from the current commit's image,
#                             no pull, no build                (after DB changes)
#   deploy.sh --rollback TAG  start an existing image webhook-hub:TAG
#
# It stops on the first problem and never rolls back by itself: it prints the
# rollback command instead, because a rollback across a migration needs a human.
#
# Overrides (for tests; the defaults fit the VPS):
#   DEPLOY_HEALTH_URL   default https://lab-2026.duckdns.org/healthz
#   DEPLOY_CURL_OPTS    default --resolve lab-2026.duckdns.org:443:127.0.0.1
#   DEPLOY_WAIT_TIMEOUT seconds to wait for a healthy container, default 150
set -euo pipefail

readonly SERVICE=webhook-hub
readonly IMAGE_REPO=webhook-hub

say() { printf 'deploy.sh: %s\n' "$*"; }
warn() { printf 'deploy.sh: WARNING: %s\n' "$*" >&2; }
die() {
  printf 'deploy.sh: ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# docker, through sudo unless this user may already use it. The revision is
# passed explicitly because sudo drops the caller's environment.
SOURCE_REVISION=unknown
DOCKER_SUDO=()
docker_cmd() {
  "${DOCKER_SUDO[@]}" env "SOURCE_REVISION=${SOURCE_REVISION}" docker "$@"
}
# Always this file only: an untracked compose.override.yaml must not change
# what runs.
compose() { docker_cmd compose -f compose.yaml "$@"; }

is_tag() { [[ "$1" =~ ^[0-9a-f]{7,40}$ ]]; }
image_exists() { docker_cmd image inspect "${IMAGE_REPO}:$1" >/dev/null 2>&1; }

# Sets RUNNING_IMAGE (e.g. webhook-hub:abc1234) and RUNNING_TAG, or "none".
# Read from the container, not from git, so a re-run after a failed attempt
# still reports what is really running. -a includes a stopped or restarting one.
read_running() {
  local cid project
  # By Compose's labels, not `compose ps`: that needs a valid configuration,
  # and after a pull with a new required variable it has none.
  project=$(sed -n 's/^name: *//p' compose.yaml | head -n 1)
  cid=$(docker_cmd ps -a -q \
    --filter "label=com.docker.compose.project=${project}" \
    --filter "label=com.docker.compose.service=${SERVICE}" | head -n 1 || true)
  if [[ -z "$cid" ]]; then
    RUNNING_IMAGE=none
    RUNNING_TAG=none
    return
  fi
  RUNNING_IMAGE=$(docker_cmd inspect --format '{{.Config.Image}}' "$cid")
  RUNNING_TAG=${RUNNING_IMAGE#"${IMAGE_REPO}:"}
}

# The rollback command for the image that ran before, if it is a usable target.
print_rollback_hint() {
  local prev=$1 now=$2
  if [[ "$prev" == none ]]; then
    say "previous: none (first deploy), so there is nothing to roll back to"
  elif [[ "$prev" == "$now" ]]; then
    say "previous: the same revision ${prev}; no different image to roll back to"
  elif ! is_tag "$prev"; then
    say "previous: ${prev}, not a revision tag, so not a rollback target"
  elif ! image_exists "$prev"; then
    say "previous: ${prev}, but that image no longer exists here"
  else
    say "previous: ${prev}. To roll back: ./deploy.sh --rollback ${prev}"
    say "  (a rollback keeps the current compose file and .env and does not undo migrations)"
  fi
}

on_failure() {
  local prev=$1
  warn "the service did not become healthy. Status and the last log lines:"
  compose ps -a "$SERVICE" >&2 || true
  compose logs --no-log-prefix --tail 30 "$SERVICE" >&2 || true
  print_rollback_hint "$prev" "$SOURCE_REVISION" >&2
  exit 1
}

# Starts the service and waits for Docker's health check. --force-recreate so
# every run starts a new container (compose keeps the old one when the image is
# unchanged); --wait fails fast on a crash loop, e.g. a failed migration.
start_service() {
  local prev=$1
  shift
  if ! compose up -d --force-recreate --wait \
    --wait-timeout "${DEPLOY_WAIT_TIMEOUT:-150}" "$@" "$SERVICE"; then
    on_failure "$prev"
  fi
  read_running
  [[ "$RUNNING_IMAGE" == "${IMAGE_REPO}:${SOURCE_REVISION}" ]] ||
    die "running image is ${RUNNING_IMAGE}, expected ${IMAGE_REPO}:${SOURCE_REVISION}"
}

# /healthz through Caddy (TLS, proxy, edge network), a few tries. /stats is
# reported but never fails the run: it answers 500 while the read-only role is
# not set up yet (README, "Read-only role"), which is expected at that point.
check_from_outside() {
  local prev=$1 url=${DEPLOY_HEALTH_URL:-https://lab-2026.duckdns.org/healthz}
  local -a opts
  read -r -a opts <<<"${DEPLOY_CURL_OPTS---resolve lab-2026.duckdns.org:443:127.0.0.1}"
  local body=""
  for _ in 1 2 3 4 5; do
    body=$(curl -fsS -m 5 "${opts[@]}" "$url" 2>/dev/null || true)
    [[ "$body" == *'"status":"ok"'* ]] && break
    body=""
    sleep 2
  done
  if [[ -z "$body" ]]; then
    warn "the container is healthy, but ${url} did not answer ok through the proxy"
    on_failure "$prev"
  fi
  say "${url}: ok"
  local stats_code
  stats_code=$(curl -sS -o /dev/null -m 5 -w '%{http_code}' "${opts[@]}" \
    "${url%/healthz}/stats" 2>/dev/null || true)
  say "${url%/healthz}/stats: ${stats_code:-no answer} (informational: /healthz does not test the read API; see README, Read-only role, step D)"
}

report_disk() {
  local count
  count=$(docker_cmd images -q "$IMAGE_REPO" | wc -l | tr -d ' ')
  say "${count} ${IMAGE_REPO} images on this host; remove old ones with: sudo docker image rm ${IMAGE_REPO}:<old-tag>"
  docker_cmd system df || true
}

warn_low_disk() {
  local avail_kb
  [[ -d /var/lib/docker ]] || return 0
  avail_kb=$(df -Pk /var/lib/docker 2>/dev/null | awk 'NR==2 {print $4}')
  if [[ -n "$avail_kb" && "$avail_kb" -lt 2097152 ]]; then
    warn "less than 2 GB free for Docker ($((avail_kb / 1024)) MB); the build may fail"
  fi
}

# What the pull brought in that this script does not handle itself.
report_changes() {
  local old=$1 new=$2 files
  [[ "$old" == "$new" ]] && return 0
  files=$(git diff --name-only "$old" "$new")
  if grep -q '^deploy/infra/' <<<"$files"; then
    warn "deploy/infra changed; this script does not touch infra. Review it, then run in ../infra: sudo docker compose up -d"
    if grep -qx 'deploy/infra/Caddyfile' <<<"$files"; then
      warn "the Caddyfile changed: it is a single-file mount, so also run in ../infra: sudo docker compose up -d --force-recreate caddy"
    fi
  fi
  if grep -q '^migrations/' <<<"$files"; then
    warn "new migrations: rolling back across this deploy is only safe if they are additive (README, Rolling back)"
  fi
  if grep -qE '^deploy/webhook-hub/(compose\.yaml|\.env\.example)$' <<<"$files"; then
    warn "compose.yaml or .env.example changed: check .env against .env.example"
  fi
  if grep -qx 'deploy/webhook-hub/deploy.sh' <<<"$files"; then
    warn "deploy.sh itself changed; the new version takes effect on the next run"
  fi
}

warn_missing_env_keys() {
  [[ -f .env.example && -f .env ]] || return 0
  local key
  while read -r key; do
    grep -q "^${key}=" .env || warn ".env has no ${key} (listed in .env.example)"
  done < <(grep -oE '^[A-Z][A-Z0-9_]*' .env.example)
}

do_deploy() {
  local branch upstream old_head new_head prev
  branch=$(git symbolic-ref -q --short HEAD || true)
  [[ "$branch" == main ]] ||
    die "the clone must be on branch main (it is on '${branch:-a detached HEAD}'): only reviewed main runs here"
  upstream=$(git rev-parse --abbrev-ref '@{upstream}' 2>/dev/null || true)
  [[ "$upstream" == origin/main ]] ||
    die "main must track origin/main (it tracks '${upstream:-nothing}')"
  [[ -z "$(git status --porcelain --untracked-files=no)" ]] ||
    die "tracked files are modified; restore them (git checkout -- <file>) before deploying: $(git status --porcelain --untracked-files=no | tr '\n' ' ')"

  read_running
  prev=$RUNNING_TAG
  old_head=$(git rev-parse HEAD)
  git pull --ff-only
  new_head=$(git rev-parse HEAD)
  SOURCE_REVISION=$(git rev-parse --short HEAD)
  say "deploying ${SOURCE_REVISION} (running before: ${prev})"
  report_changes "$old_head" "$new_head"
  warn_missing_env_keys

  if ! compose config -q; then
    die "compose cannot read its configuration (often a new required variable; compare .env with .env.example). Nothing was changed: the old container keeps running, the checkout is now at ${SOURCE_REVISION}. Fix .env and run deploy.sh again."
  fi
  warn_low_disk
  start_service "$prev" --build
  check_from_outside "$prev"
  say "deployed ${SOURCE_REVISION}"
  print_rollback_hint "$prev" "$SOURCE_REVISION"
  report_disk
}

do_recreate() {
  local prev
  [[ -z "$(git status --porcelain --untracked-files=no)" ]] ||
    warn "tracked files are modified; the current compose.yaml is used as it is"
  read_running
  prev=$RUNNING_TAG
  SOURCE_REVISION=$(git rev-parse --short HEAD)
  image_exists "$SOURCE_REVISION" ||
    die "no image ${IMAGE_REPO}:${SOURCE_REVISION} for the current commit; run deploy.sh (without options) first"
  compose config -q || die "compose cannot read its configuration; compare .env with .env.example"
  say "re-creating the container from ${IMAGE_REPO}:${SOURCE_REVISION} (no pull, no build)"
  start_service "$prev" --no-build --pull never
  check_from_outside "$prev"
  say "re-created ${SOURCE_REVISION}"
}

do_rollback() {
  local tag=$1 prev
  is_tag "$tag" || die "'${tag}' is not a revision tag (7 to 40 hex characters); list images with: sudo docker images ${IMAGE_REPO}"
  image_exists "$tag" || die "image ${IMAGE_REPO}:${tag} does not exist here; list images with: sudo docker images ${IMAGE_REPO}"
  [[ -z "$(git status --porcelain --untracked-files=no)" ]] ||
    warn "tracked files are modified; the current compose.yaml is used as it is. Restore it with git checkout before the next deploy"
  read_running
  prev=$RUNNING_TAG
  SOURCE_REVISION=$tag
  compose config -q || die "compose cannot read its configuration; compare .env with .env.example"
  say "rolling back from ${prev} to ${tag} (the compose file and .env stay as they are now)"
  start_service "$prev" --no-build --pull never
  check_from_outside "$prev"
  say "rolled back to ${tag}. Migrations are not undone; the git checkout is unchanged, so the next deploy.sh deploys main again"
}

main() {
  local mode=deploy tag=""
  case "${1:-}" in
    "") ;;
    --recreate) mode=recreate ;;
    --rollback)
      mode=rollback
      tag=${2:-}
      [[ -n "$tag" ]] || die "--rollback needs a tag"
      ;;
    -h | --help)
      usage
      return 0
      ;;
    *) die "unknown option '$1' (see --help)" ;;
  esac

  [[ "$(id -u)" -ne 0 ]] ||
    die "run as the normal user that owns the clone, not as root or with sudo: git must keep owning .git (the script uses sudo for docker itself)"

  cd "$(dirname "${BASH_SOURCE[0]}")"
  local here top
  here=$(pwd -P)
  top=$(git rev-parse --show-toplevel 2>/dev/null) || die "${here} is not inside a git clone"
  [[ "$here" == "$(cd "$top" && pwd -P)/deploy/webhook-hub" && -f compose.yaml ]] ||
    die "deploy.sh must stay in deploy/webhook-hub of the clone"

  # One run at a time. The lock file lives in .git, so it is never untracked.
  command -v flock >/dev/null || die "flock is missing (package util-linux)"
  exec 9>"$(git rev-parse --absolute-git-dir)/deploy.lock"
  flock -n 9 || die "another deploy.sh is running"

  if ! docker info >/dev/null 2>&1; then
    DOCKER_SUDO=(sudo)
    # Ask for a password (if any) now, not halfway through.
    sudo -v || die "docker needs sudo, and sudo is not available"
  fi

  case "$mode" in
    deploy) do_deploy ;;
    recreate) do_recreate ;;
    rollback) do_rollback "$tag" ;;
  esac
}

# Everything runs from main, which bash has fully read before it starts, so a
# git pull that replaces this file cannot change the run in progress.
main "$@"
exit
