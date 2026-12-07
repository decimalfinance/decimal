#!/usr/bin/env bash
# Move the dev role, usdc_ops, to this machine's own password.
#
# Run by `make dev` only, on every start. The first time, it sets the role's
# password to DECIMAL_DB_PASSWORD from ~/.config/decimal/postgres-password.env
# (db-password.sh). After that, the new password already works and it does
# nothing. It only changes a password: every row stays where it is.
#
# Step by step:
#   1. Check a wrong password is refused over TCP inside the container. If it
#      isn't, a password can't be checked there, so it stops and changes nothing.
#   2. If this machine's password already works, it is done.
#   3. Keep the role's stored hash (in memory only), then set the new password
#      through the container's socket, which needs no password.
#   4. Check the new password works. If it doesn't, put the kept hash back, so
#      the old password works again, say so, and stop.
#
# DECIMAL_PG_CONTAINER names the container (default usdc-ops-postgres); the
# tests point it at a throwaway one.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONTAINER="${DECIMAL_PG_CONTAINER:-usdc-ops-postgres}"
ROLE=usdc_ops
FILE="$("$ROOT/scripts/db-password.sh")"
# shellcheck disable=SC1090
source "$FILE"

fail() {
  echo "" >&2
  echo "Could not move the dev database to this machine's password: $1" >&2
  echo "$2" >&2
  exit 1
}

if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" != "true" ]]; then
  fail "Postgres ($CONTAINER) isn't running." "Nothing was changed."
fi

# Over the socket, as the superuser: no password needed.
socket_psql() { docker exec -i "$CONTAINER" psql -v ON_ERROR_STOP=1 -qAt -U "$ROLE" -d postgres "$@"; }

# Over TCP to the container's own address, which pg_hba checks with a
# password (127.0.0.1 and the socket are trusted). The password travels in the
# environment, never on a command line.
password_works() {
  PGPASSWORD="$1" docker exec -e PGPASSWORD "$CONTAINER" sh -c \
    'psql -h "$(hostname -i | cut -d" " -f1)" -U '"$ROLE"' -d postgres -Atc "SELECT 1"' >/dev/null 2>&1
}

if password_works "not-the-password-$RANDOM$RANDOM"; then
  fail "a wrong password was accepted, so the check can't be trusted." "Nothing was changed."
fi

if password_works "$DECIMAL_DB_PASSWORD"; then
  exit 0
fi

old_hash="$(socket_psql -c "SELECT coalesce(rolpassword, '') FROM pg_authid WHERE rolname = '$ROLE'" 2>/dev/null)" \
  || fail "could not read the role through the container's socket." "Nothing was changed."

if ! socket_psql >/dev/null 2>&1 <<SQL
ALTER ROLE $ROLE PASSWORD '${DECIMAL_DB_PASSWORD}';
SQL
then
  fail "Postgres refused the change." "Nothing was changed; the old password still works."
fi

if ! password_works "$DECIMAL_DB_PASSWORD"; then
  if [[ -n "$old_hash" ]]; then restore="'${old_hash}'"; else restore="NULL"; fi
  if socket_psql >/dev/null 2>&1 <<SQL
ALTER ROLE $ROLE PASSWORD ${restore};
SQL
  then
    fail "the new password did not work after setting it." "It was put back: the old password still works."
  fi
  fail "the new password did not work, and putting the old one back failed too." \
    "Run scripts/db-move-dev-password.sh again, or ask for help before anything else."
fi

echo "Moved the dev database to this machine's own password ($FILE). Every row is where it was."
