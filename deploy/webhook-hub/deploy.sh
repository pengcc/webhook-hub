#!/usr/bin/env bash
# Deploys, re-creates or rolls back the webhook-hub application on the VPS.
# Run it as the normal user that owns the clone (not with sudo); it uses sudo
# only for docker. See ../README.md, "Updating" and "Rolling back".
#
#   deploy.sh                 pull main, build, start, check   (an update)
#   deploy.sh --infra-applied the same, after applying a deploy/infra change
#   deploy.sh --recreate      new container from the current commit's image,
#                             no pull, no build                (after DB changes)
#   deploy.sh --rollback TAG  start an existing image webhook-hub:TAG
#
# It stops on the first problem and never rolls back by itself: it prints the
# rollback command instead, because a rollback across a migration needs a human.
#
# Overrides (for tests; the defaults fit the VPS):
#   DEPLOY_PROJECT      Compose project name, default webhook-hub
#   DEPLOY_HEALTH_URL   default https://lab-2026.duckdns.org/healthz
#   DEPLOY_CURL_OPTS    default --resolve lab-2026.duckdns.org:443:127.0.0.1
#   DEPLOY_WAIT_TIMEOUT seconds to wait for a healthy container, default 150
set -euo pipefail

readonly SERVICE=webhook-hub
readonly IMAGE_REPO=webhook-hub
# Pinned with -p on every compose call and used for the label lookup, so both
# always agree. It matches `name:` in compose.yaml.
readonly PROJECT=${DEPLOY_PROJECT:-webhook-hub}
# Absolute, set in main: printed commands must work from any directory.
SCRIPT=""
INFRA_DIR=""

say() { printf 'deploy.sh: %s\n' "$*"; }
warn() { printf 'deploy.sh: WARNING: %s\n' "$*" >&2; }
die() {
  printf 'deploy.sh: ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  sed -n '2,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# docker, through sudo unless this user may already use it. Both ways start
# docker with a clean environment (sudo resets it; env -i does the same for the
# direct path), so a COMPOSE_PROJECT_NAME, COMPOSE_PROFILES or an exported
# secret in the caller's shell cannot change what runs. The revision is passed
# on, and on the direct path the variables that pick the daemon and the CLI
# configuration, so the access check below and the real calls reach the same
# daemon.
SOURCE_REVISION=unknown
USE_SUDO=false
docker_direct() {
  local -a vars=("PATH=${PATH}" "HOME=${HOME}" "SOURCE_REVISION=${SOURCE_REVISION}")
  local name
  for name in DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG; do
    [[ -n "${!name:-}" ]] && vars+=("${name}=${!name}")
  done
  env -i "${vars[@]}" docker "$@"
}
docker_cmd() {
  if [[ "$USE_SUDO" == true ]]; then
    sudo env "SOURCE_REVISION=${SOURCE_REVISION}" docker "$@"
  else
    docker_direct "$@"
  fi
}
# Always this file only: an untracked compose.override.yaml must not change
# what runs.
compose() { docker_cmd compose -p "$PROJECT" -f compose.yaml "$@"; }

is_tag() { [[ "$1" =~ ^[0-9a-f]{7,40}$ ]]; }
image_exists() { docker_cmd image inspect "${IMAGE_REPO}:$1" >/dev/null 2>&1; }

# Revisions that passed every check, newest last (the last 20), kept in .git so
# the file is never untracked. A failed deploy leaves its own container behind,
# so "what ran before this run" alone can point at a broken image.
GOOD_FILE=""
good_revisions() { cat "$GOOD_FILE" 2>/dev/null || true; }
record_good() {
  local tmp="${GOOD_FILE}.tmp"
  { good_revisions | grep -vx "$SOURCE_REVISION" || true; printf '%s\n' "$SOURCE_REVISION"; } |
    tail -n 20 >"$tmp"
  mv "$tmp" "$GOOD_FILE"
}

# Sets RUNNING_IMAGE (e.g. webhook-hub:abc1234) and RUNNING_TAG, or "none".
# Read from the container, not from git, so a re-run after a failed attempt
# still reports what is really there. By Compose's labels, not `compose ps`:
# that needs a valid configuration, and after a pull with a new required
# variable it has none. -a includes a stopped or restarting container;
# one-off containers from `compose run` are left out.
read_running() {
  local ids cid
  ids=$(docker_cmd ps -a -q \
    --filter "label=com.docker.compose.project=${PROJECT}" \
    --filter "label=com.docker.compose.service=${SERVICE}" \
    --filter "label=com.docker.compose.oneoff=False") ||
    die "cannot list containers (docker or sudo failed)"
  cid=${ids%%$'\n'*}
  if [[ -z "$cid" ]]; then
    RUNNING_IMAGE=none
    RUNNING_TAG=none
    return
  fi
  RUNNING_IMAGE=$(docker_cmd inspect --format '{{.Config.Image}}' "$cid")
  RUNNING_TAG=${RUNNING_IMAGE#"${IMAGE_REPO}:"}
}

usable_target() { [[ -n "$1" && "$1" != "$2" ]] && is_tag "$1" && image_exists "$1"; }

# Which image to roll back to: the newest revision that passed every check and
# is not the one running now. Only when none is recorded yet (the first runs of
# this script) the image that ran before this run, which predates the script.
print_rollback_hint() {
  local prev=$1 now=$2 goods newest cand target=""
  goods=$(good_revisions)
  newest=$(tail -n 1 <<<"$goods")
  while read -r cand; do
    if usable_target "$cand" "$now"; then
      target=$cand
      break
    fi
  done < <(grep . <<<"$goods" | tac)
  if [[ -z "$target" && -z "$goods" ]] && usable_target "$prev" "$now"; then
    target=$prev
  fi
  say "before this run: ${prev}; newest revision that passed all checks: ${newest:-none recorded yet}"
  if [[ -n "$target" ]]; then
    say "to roll back: ${SCRIPT} --rollback ${target}"
    say "  (a rollback keeps the current compose file and .env and does not undo migrations)"
  else
    say "no other usable image to roll back to; list images with: sudo docker images ${IMAGE_REPO}"
  fi
}

on_failure() {
  local prev=$1 reason=$2
  warn "${reason}. Status and the last log lines:"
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
    on_failure "$prev" "the service did not become healthy"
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
    on_failure "$prev" "the container is healthy, but ${url} did not answer ok through the proxy"
  fi
  say "${url}: ok"
  local stats_code
  stats_code=$(curl -sS -o /dev/null -m 5 -w '%{http_code}' "${opts[@]}" \
    "${url%/healthz}/stats" 2>/dev/null || true)
  say "${url%/healthz}/stats: ${stats_code:-no answer} (informational: /healthz does not test the read API; see README, Read-only role, step D)"
}

report_disk() {
  local ids count
  ids=$(docker_cmd images -q "$IMAGE_REPO" | sort -u)
  count=$(grep -c . <<<"$ids" || true)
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

# What changed between the revision that runs now and the new HEAD, so the
# report is the same whether this run pulled, someone pulled by hand before (as
# the first run must, to get this script), or an earlier run pulled and then
# failed. When the running revision is not a commit here (none, unknown, an
# image tagged by hand), the base is the newest revision that passed all checks
# and is a commit here, and only without one HEAD before the pull; a plain
# re-run then cannot skip the infra stop as long as such a revision exists.
# Returns 1 when deploy/infra changed and the caller must stop.
is_commit() { is_tag "$1" && git cat-file -e "${1}^{commit}" 2>/dev/null; }
report_changes() {
  local prev=$1 pulled_from=$2 new=$3 base="" cand files
  if is_commit "$prev"; then
    base=$prev
  else
    while read -r cand; do
      if is_commit "$cand"; then
        base=$cand
        break
      fi
    done < <(good_revisions | grep . | tac)
  fi
  [[ -n "$base" ]] || base=$pulled_from
  base=$(git rev-parse --short "$base")
  [[ "$(git rev-parse "$base")" == "$(git rev-parse "$new")" ]] && return 0
  files=$(git diff --name-only "$base" "$new")
  if grep -qE '^(migrations/|deploy/infra/|deploy/webhook-hub/(compose\.yaml|\.env\.example|deploy\.sh)$)' <<<"$files"; then
    say "changes since ${base} that need attention:"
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
  if grep -q '^deploy/infra/' <<<"$files"; then
    warn "deploy/infra changed; this script does not touch infra."
    warn "  Review it, then run: cd ${INFRA_DIR} && sudo docker compose up -d"
    if grep -qx 'deploy/infra/Caddyfile' <<<"$files"; then
      warn "  The Caddyfile changed (a single-file mount), so also: sudo docker compose up -d --force-recreate caddy"
    fi
    return 1
  fi
  return 0
}

warn_missing_env_keys() {
  [[ -f .env.example && -f .env ]] || return 0
  local key
  while read -r key; do
    grep -q "^${key}=" .env || warn ".env has no ${key} (listed in .env.example)"
  done < <(grep -oE '^[A-Z][A-Z0-9_]*' .env.example)
}

do_deploy() {
  local infra_applied=$1 branch upstream old_head prev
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
  # 9>&- : git may leave a background maintenance process; it must not keep
  # holding the deploy lock.
  git pull --ff-only 9>&-
  SOURCE_REVISION=$(git rev-parse --short HEAD)
  say "deploying ${SOURCE_REVISION} (running before: ${prev})"
  if ! report_changes "$prev" "$old_head" HEAD; then
    if [[ "$infra_applied" == true ]]; then
      warn "continuing because of --infra-applied"
    else
      die "stopped before building: apply the infra change first (commands above), then run: ${SCRIPT} --infra-applied. Nothing was changed; the checkout is now at ${SOURCE_REVISION}."
    fi
  fi
  warn_missing_env_keys

  if ! compose config -q; then
    die "compose cannot read its configuration (often a new required variable; compare .env with .env.example). Nothing was changed: the old container keeps running, the checkout is now at ${SOURCE_REVISION}. Fix .env and run deploy.sh again."
  fi
  warn_low_disk
  start_service "$prev" --build
  check_from_outside "$prev"
  record_good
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
  record_good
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
  record_good
  say "rolled back to ${tag}. Migrations are not undone; the git checkout is unchanged, so the next deploy.sh deploys main again"
}

main() {
  local mode=deploy tag="" infra_applied=false max_args=1
  [[ "${1:-}" == --rollback ]] && max_args=2
  (($# <= max_args)) || die "too many arguments: $* (one option at a time; see --help)"
  case "${1:-}" in
    "") ;;
    --infra-applied) infra_applied=true ;;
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
  local here top git_dir
  here=$(pwd -P)
  # git's own message matters here: "dubious ownership" means another user
  # owns the clone, not that it is missing.
  top=$(git rev-parse --show-toplevel 2>&1) ||
    die "git cannot use ${here}: ${top}
  Run deploy.sh as the user that owns the clone; do not add a safe.directory exception."
  [[ "$here" == "$(cd "$top" && pwd -P)/deploy/webhook-hub" && -f compose.yaml ]] ||
    die "deploy.sh must stay in deploy/webhook-hub of the clone"
  SCRIPT="${here}/deploy.sh"
  INFRA_DIR=$(cd "${here}/../infra" 2>/dev/null && pwd -P) ||
    die "${here}/../infra is missing: the clone is incomplete"
  git_dir=$(git rev-parse --absolute-git-dir)
  GOOD_FILE="${git_dir}/deploy-good-revisions"

  # One run at a time. The lock file lives in .git, so it is never untracked.
  command -v flock >/dev/null || die "flock is missing (package util-linux)"
  exec 9>"${git_dir}/deploy.lock"
  flock -n 9 || die "another deploy.sh is running"

  if ! docker_direct info >/dev/null 2>&1; then
    USE_SUDO=true
    # Ask for a password (if any) now, not halfway through. Not a bare
    # `sudo -v`: with a passwordless (NOPASSWD) rule it can still ask for a
    # password (seen on the VPS, sudo 1.9.15), while `sudo <command>` does not.
    sudo -n true 2>/dev/null || sudo -v || die "docker needs sudo, and sudo is not available"
  fi

  case "$mode" in
    deploy) do_deploy "$infra_applied" ;;
    recreate) do_recreate ;;
    rollback) do_rollback "$tag" ;;
  esac
}

# Everything runs from main, which bash has fully read before it starts, so a
# git pull that replaces this file cannot change the run in progress.
main "$@"
exit
