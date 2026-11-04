#!/usr/bin/env bash
# Nightly copy of the state that cannot be rebuilt.
#
# The pool itself is on chain and the index replays from it, so losing that
# costs time rather than data. What does not come back is the ledger beside
# it — which mandates exist, what each has spent — and the saved flow in the
# playground. Those are what this is for.
#
# SQLite gets .backup rather than a copy: the daemon is writing while this
# runs, and a tar of a live database is a file that looks fine until it is
# needed. redb has no such call, so the wallets are taken as they lie and are
# the weakest part of this; they hold nonces, which the chain can re-derive.
#
#   ./deploy/backup.sh
set -euo pipefail

REGION=${REGION:-eu-west-1}
BUCKET=${BUCKET:-veil402-backups-954903081032}
STAMP=$(date -u +%Y-%m-%dT%H%M%SZ)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

VOLUMES=${VOLUMES:-veil402_daemon-state veil402_langflow-data veil402_gateway-state veil402_relay-state veil402_caddy-data}
DB=/var/lib/docker/volumes/veil402_daemon-state/_data/veil402.db

say() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$1"; }

say "backup $STAMP -> s3://$BUCKET/backups/$STAMP/"

# The ledger first, and consistently, because it is the part that matters.
if [ -f "$DB" ]; then
  sqlite3 "$DB" ".backup '$WORK/veil402.db'"
  # An integrity check here, not at restore time: a backup that is already
  # broken should be noticed on the night it is taken.
  ok=$(sqlite3 "$WORK/veil402.db" "PRAGMA integrity_check;")
  [ "$ok" = ok ] || { echo "integrity_check said: $ok" >&2; exit 1; }
  gzip -9 "$WORK/veil402.db"
  aws s3 cp "$WORK/veil402.db.gz" "s3://$BUCKET/backups/$STAMP/veil402.db.gz" --region "$REGION" --only-show-errors
  say "ledger ok ($(sqlite3 "$DB" 'SELECT COUNT(*) FROM agents;') mandates)"
else
  echo "no database at $DB" >&2; exit 1
fi

for v in $VOLUMES; do
  docker run --rm -v "$v:/src:ro" -v "$WORK:/out" busybox:1.37 \
    tar czf "/out/$v.tgz" -C /src . 2>/dev/null
  aws s3 cp "$WORK/$v.tgz" "s3://$BUCKET/backups/$STAMP/$v.tgz" --region "$REGION" --only-show-errors
  say "$v $(du -h "$WORK/$v.tgz" | cut -f1)"
  rm -f "$WORK/$v.tgz"
done

# A pointer to the newest one, so a restore does not begin by listing dates.
echo "$STAMP" > "$WORK/LATEST"
aws s3 cp "$WORK/LATEST" "s3://$BUCKET/backups/LATEST" --region "$REGION" --only-show-errors
say "done"
