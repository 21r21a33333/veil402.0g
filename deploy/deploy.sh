#!/usr/bin/env bash
# Moves the host onto a given build, and puts it back if that build does not
# come up.
#
# Run on the host, by the workflow, through SSM. The tag is a commit sha, so
# what is running is always traceable to a commit, and the previous one is
# read out of the env file before it is overwritten — that is what makes the
# rollback at the end possible without the caller having to remember anything.
#
#   ./deploy/deploy.sh 8c58cb8
set -euo pipefail

TAG=${1:?usage: deploy.sh <tag>}
APP=${APP:-/home/ec2-user/veil402}
ENV_FILE="$APP/.deploy.env"
REGION=${REGION:-eu-west-1}
REGISTRY=${REGISTRY:-954903081032.dkr.ecr.eu-west-1.amazonaws.com}
# The daemon replays the pool from its first block on a cold start, and that
# is slower than everything else here put together.
DEADLINE=${DEADLINE:-240}

cd "$APP"
compose() { docker compose --env-file "$ENV_FILE" "$@"; }

PREV=$(sed -n 's/^TAG=//p' "$ENV_FILE")

# A commit that changes no image input publishes nothing, so there is no
# build under its sha to move to. It still has config to apply.
if [ "$TAG" = keep ]; then
  [ -n "$PREV" ] || { echo "nothing built and nothing running to keep" >&2; exit 1; }
  echo "no new build; staying on $PREV"
  TAG=$PREV
fi

echo "deploying $TAG (currently $PREV)"

set_tag() {
  # A key that is absent on the first run has to be appended, not replaced.
  if grep -q '^TAG=' "$ENV_FILE"; then
    sed -i "s/^TAG=.*/TAG=$1/" "$ENV_FILE"
  else
    echo "TAG=$1" >> "$ENV_FILE"
  fi
}

# A service is settled when it is running, and healthy too if it says so.
# The listing has to be --all: a container that crashed is simply absent from
# the default one, which would otherwise read as nothing wrong.
settled() {
  local bad
  bad=$(compose ps --all --format '{{.Service}} {{.State}} {{.Health}}' | awk '
    $1 == "langflow-init" { next }            # one-shot; exiting is success
    $2 != "running"       { print; next }
    $3 != "" && $3 != "healthy" { print }')
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

wait_for_health() {
  local waited=0
  until settled >/dev/null 2>&1; do
    if [ "$waited" -ge "$DEADLINE" ]; then
      echo "still not healthy after ${DEADLINE}s:"
      settled || true
      return 1
    fi
    sleep 5
    waited=$((waited + 5))
  done
  echo "healthy after ${waited}s"
}

# The registry takes the instance role rather than a password: nothing to
# store on the host, and the token it hands back lasts twelve hours.
ecr_login() {
  aws ecr get-login-password --region "$REGION" \
    | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
}

bring_up() {
  set_tag "$1"
  ecr_login
  compose pull --quiet
  compose up -d --remove-orphans
}

if bring_up "$TAG" && wait_for_health; then
  echo "deployed $TAG"
  # Keeping the last few builds is what makes a rollback instant; without it
  # the pull below would have to cross the network at the worst moment.
  docker image prune -f --filter 'until=168h' >/dev/null 2>&1 || true
  exit 0
fi

echo "rolling back to $PREV"
if [ -z "$PREV" ]; then
  echo "no previous tag recorded; leaving the host as it is for inspection" >&2
  exit 1
fi

bring_up "$PREV"
if wait_for_health; then
  echo "rolled back to $PREV; $TAG was not deployed" >&2
else
  echo "rollback to $PREV did not come up either; the host needs a look" >&2
fi
exit 1
