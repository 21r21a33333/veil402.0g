#!/usr/bin/env bash
# Removes mandates issued while building, so a demo opens on the product
# rather than the workshop.
#
# The pool is left alone. Its notes, its balance and the calls already settled
# against them are what make the console worth looking at — an empty pool
# shows nothing. Only the named mandates go, along with the charges filed
# under them, which would otherwise read as spend by an agent that no longer
# exists.
#
# The daemon must be stopped: SQLite tolerates a second writer, and the
# daemon's own view of an agent it is serving would not survive it.
#
#   ./deploy/prune-demo-state.sh veil402.db 0.25 reveal-demo ci-runner
set -euo pipefail

DB=${1:?usage: prune-demo-state.sh <sqlite-path> <label>...}
shift
[ $# -gt 0 ] || { echo "name at least one mandate to remove" >&2; exit 2; }

command -v sqlite3 >/dev/null || { echo "sqlite3 is not installed" >&2; exit 2; }
[ -f "$DB" ] || { echo "no database at $DB" >&2; exit 2; }

quoted=$(printf "'%s'," "$@"); quoted=${quoted%,}

echo "About to remove from $DB:"
sqlite3 "$DB" "SELECT '  ' || label || '  (' || id || ', ' || calls || ' calls, ' ||
  printf('%.6f', spent / 1000000.0) || ' USDC)' FROM agents WHERE label IN ($quoted);"

count=$(sqlite3 "$DB" "SELECT COUNT(*) FROM agents WHERE label IN ($quoted);")
[ "$count" -gt 0 ] || { echo "nothing matched; leaving the database alone"; exit 0; }

read -r -p "Remove $count mandate(s) and their charges? [y/N] " answer
[ "$answer" = "y" ] || { echo "left alone"; exit 0; }

sqlite3 "$DB" <<SQL
BEGIN;
DELETE FROM charges WHERE agent IN (SELECT id FROM agents WHERE label IN ($quoted));
DELETE FROM agents WHERE label IN ($quoted);
COMMIT;
SQL

echo "removed $count. Remaining mandates:"
sqlite3 "$DB" "SELECT '  ' || label || '  ' || calls || ' calls' FROM agents ORDER BY created;"
