#!/usr/bin/env bash
# Runs deploy/webhook-hub/deploy.sh on the VPS over ssh, from your own machine.
#
#   DEPLOY_HOST=<host or ~/.ssh/config alias> pnpm deploy:prod
#   DEPLOY_HOST=... pnpm deploy:prod --recreate
#   DEPLOY_HOST=... pnpm deploy:prod --rollback <tag>
#
# The host is deliberately not in the repository: set it in your shell profile
# or use an alias from ~/.ssh/config. Arguments go to deploy.sh unchanged, which
# validates them. This script pulls nothing itself: deploy.sh does the
# `git pull --ff-only` on the VPS, so what it deploys is whatever origin/main
# has been pushed, not your local checkout. The first time after deploy.sh
# itself changed on main, pull by hand on the VPS (see deploy/README.md).
set -euo pipefail

host="${DEPLOY_HOST:-}"
dir="${DEPLOY_DIR:-/opt/webhook-hub}"

if [[ -z "$host" ]]; then
  echo "deploy-prod: set DEPLOY_HOST to the VPS host or a ~/.ssh/config alias" >&2
  exit 2
fi
# A leading '-' would be read by ssh as an option, spaces or shell characters
# would not be a host at all.
if [[ ! "$host" =~ ^[A-Za-z0-9][A-Za-z0-9._@:-]*$ ]]; then
  echo "deploy-prod: DEPLOY_HOST does not look like a host name or alias" >&2
  exit 2
fi
if [[ ! "$dir" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
  echo "deploy-prod: DEPLOY_DIR must be an absolute path without spaces" >&2
  exit 2
fi

remote="$dir/deploy/webhook-hub/deploy.sh"
for arg in "$@"; do
  # %q quotes for the remote shell, so an argument cannot become a command.
  remote+=" $(printf '%q' "$arg")"
done

# Keepalives: the build can be quiet for a while.
exec ssh -o ServerAliveInterval=15 -- "$host" "$remote"
