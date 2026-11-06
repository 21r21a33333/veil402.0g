#!/usr/bin/env bash
# Moves the host onto a given build, and puts it back if that build does not
# come up.
#
# Run on the host, by the workflow, through SSM. The tag is a commit sha, so
# what is running is always traceable to a commit, and the previous one is
# read out of the env file before it is overwritten — that is what makes the
# rollback at the end possible without the caller having to remember anything.
#
#   ./deploy/deploy.sh 8c58cb8      a build to move to
#   ./deploy/deploy.sh keep         config only; stay on what is running
set -euo pipefail

TAG=${1:?usage: deploy.sh <tag|keep>}
APP=${APP:-/home/ec2-user/veil402}
ENV_FILE="$APP/.deploy.env"
REGION=${REGION:-eu-west-1}
REGISTRY=${REGISTRY:-954903081032.dkr.ecr.eu-west-1.amazonaws.com}
BUCKET=${BUCKET:-veil402-backups-954903081032}
# Every secret the services need. Writing a file with fewer would start the
# stack with a key missing, which fails later and further away.
SECRETS=${SECRETS:-13}
# The daemon replays the pool from its cursor on a cold start, and that is
# slower than everything else here put together.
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

# The secrets live in SSM and the rest beside this script, so the file the
# services read is assembled here rather than edited in place on the host —
# which is how it drifted from the repository in the first place.
materialise_env() {
  local raw; raw=$(mktemp); local out; out=$(mktemp)
  trap 'rm -f "$raw" "$out"' RETURN

  aws ssm get-parameters-by-path --region "$REGION" --path /veil402/env \
    --with-decryption --recursive --output json > "$raw" || {
      echo "could not read secrets from SSM" >&2; return 1; }

  python3 - "$APP/deploy/env.defaults" "$raw" "$out" "$SECRETS" <<'PY' || return 1
import json, sys
defaults, raw, out, want = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
rows = json.load(open(raw))["Parameters"]
if len(rows) < want:
    sys.exit(f"only {len(rows)} of {want} secrets came back; refusing to write a partial file")
held = {p["Name"].rsplit("/", 1)[1]: p["Value"] for p in rows}
with open(out, "w") as f:
    f.write(open(defaults).read().rstrip() + "\n\n# --- from SSM ---\n")
    for name in sorted(held):
        # Anything that is not one line is not an environment variable. The
        # Arc credentials are a JSON document and have their own file below;
        # left here they end the env file at the first newline.
        if "\n" in held[name]:
            continue
        f.write(f"{name}={held[name]}\n")

# The second daemon is the same image with another wallet, and the key names
# it reads are fixed. So its own file renames them, and compose layers it
# over the shared one — interpolation would read the deploy's file instead,
# which is a different thing entirely.
pairs = [("VEIL_B_SPEND_KEY", "VEIL_SPEND_KEY"),
         ("VEIL_B_VIEW_KEY", "VEIL_VIEW_KEY"),
         ("VEIL_B_SIGNER_KEY", "VEIL_SIGNER_KEY")]
if all(a in held for a, _ in pairs):
    with open(out + ".b", "w") as f:
        for a, b in pairs:
            f.write(f"{b}={held[a]}\n")
    print(f"env assembled: defaults + {len(rows)} secrets, and a wallet for the second daemon")
if "ARC_CREDENTIALS" in held:
    # Its own file because the CLI reads a file, not an environment.
    with open(out + ".arc", "w") as f:
        f.write(held["ARC_CREDENTIALS"])
else:
    print(f"env assembled: defaults + {len(rows)} secrets")
PY

  chmod 600 "$out"
  mv "$out" "$APP/.env"
  chmod 600 "$APP/.env"
  if [ -f "$out.b" ]; then
    chmod 600 "$out.b"
    mv "$out.b" "$APP/.env.b"
    chmod 600 "$APP/.env.b"
  fi
  if [ -f "$out.arc" ]; then
    mkdir -p "$APP/.arc-studio"
    chmod 700 "$APP/.arc-studio"
    mv "$out.arc" "$APP/.arc-studio/credentials.json"
    chmod 600 "$APP/.arc-studio/credentials.json"
    # The image runs as the node user, which has to be able to read it.
    chown -R 1000:1000 "$APP/.arc-studio" 2>/dev/null || true
  fi
}

# Config travels with the build it was written for. Rolling the images back
# without it leaves old binaries reading new settings, which is how a failed
# deploy becomes a failed rollback rather than a recovered host.
restore_config() {
  local tmp; tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN

  aws s3 cp "s3://$BUCKET/releases/$1.tgz" "$tmp/release.tgz" \
    --region "$REGION" --only-show-errors || {
      echo "no release archive for $1; keeping the config that is here" >&2
      return 1; }

  # compose.yaml and the defaults, never deploy/ wholesale: this script is
  # being read from that directory as it runs.
  tar xzf "$tmp/release.tgz" -C "$tmp" compose.yaml deploy/env.defaults || return 1
  cp "$tmp/compose.yaml" "$APP/compose.yaml"
  cp "$tmp/deploy/env.defaults" "$APP/deploy/env.defaults"
}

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
    | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null 2>&1
}

# Whether a tag can be reached at all. An image built on the host and never
# pushed is not a rollback target, and finding that out mid-failure turns one
# problem into two.
reachable() {
  docker image inspect "$REGISTRY/veil402-daemon:$1" >/dev/null 2>&1 && return 0
  aws ecr describe-images --region "$REGION" --repository-name veil402-daemon \
    --image-ids "imageTag=$1" >/dev/null 2>&1
}

bring_up() {
  set_tag "$1"
  ecr_login
  # A rollback may be to an image only still in the local cache, so a pull
  # that comes up short is not fatal by itself; up is what decides.
  compose pull --quiet || echo "pull incomplete; using what is cached"
  compose up -d --remove-orphans
}

echo "deploying $TAG (currently ${PREV:-nothing})"
materialise_env

if bring_up "$TAG" && wait_for_health; then
  echo "deployed $TAG"
  # Keeping recent builds is what makes a rollback instant rather than a
  # download at the worst possible moment.
  docker image prune -f --filter 'until=168h' >/dev/null 2>&1 || true
  exit 0
fi

if [ -z "$PREV" ] || [ "$PREV" = "$TAG" ]; then
  echo "nothing to roll back to; leaving the host as it is for inspection" >&2
  exit 1
fi

if ! reachable "$PREV"; then
  echo "previous tag $PREV is in neither the registry nor the local cache;" >&2
  echo "leaving the host as it is rather than failing twice" >&2
  exit 1
fi

echo "rolling back to $PREV"
# Best effort: an archive that is missing is a reason to try the images
# anyway, not a reason to stop.
if restore_config "$PREV"; then materialise_env || true; fi
if bring_up "$PREV" && wait_for_health; then
  echo "rolled back to $PREV; $TAG was not deployed" >&2
else
  echo "rollback to $PREV did not come up either; the host needs a look" >&2
fi
exit 1
