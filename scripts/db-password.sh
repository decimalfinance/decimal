#!/usr/bin/env bash
# The local Postgres passwords live on this machine, never in the repo.
#
# The repo is public and its old dev password is in its history, so each
# machine makes its own on first use: whichever of `make dev`, `make bench` or
# `make test` runs first calls this, and so does scripts/compose.sh.
#
#   ~/.config/decimal/postgres-password.env   (mode 0600)
#     DECIMAL_DB_PASSWORD        the dev role, usdc_ops     (make dev)
#     DECIMAL_AGENT_DB_PASSWORD  the agent role, usdc_ops_agent
#                                (make bench, make test, every database but usdc_ops_local)
#
# Prints the file's path and nothing else, so a caller does
#   source "$(scripts/db-password.sh)"
# A second call keeps what is there; it only adds a key that is missing.
set -euo pipefail

DIR="${HOME:?HOME is not set}/.config/decimal"
FILE="$DIR/postgres-password.env"

random_hex() { od -An -tx1 -N24 /dev/urandom | tr -d ' \n'; }

umask 077
mkdir -p "$DIR"

if [[ ! -f "$FILE" ]]; then
  # Written whole to a temporary file and moved into place, so a reader never
  # sees half a file and two first runs can't interleave.
  tmp="$(mktemp "$DIR/.postgres-password.XXXXXX")"
  {
    echo "# Decimal's local Postgres passwords. Made by scripts/db-password.sh."
    echo "DECIMAL_DB_PASSWORD=$(random_hex)"
    echo "DECIMAL_AGENT_DB_PASSWORD=$(random_hex)"
  } >"$tmp"
  chmod 600 "$tmp"
  # -n: if another run got there first, its file stands.
  mv -n "$tmp" "$FILE" || true
  rm -f "$tmp"
fi

for key in DECIMAL_DB_PASSWORD DECIMAL_AGENT_DB_PASSWORD; do
  if ! grep -q "^$key=[0-9a-f]\{48\}\$" "$FILE"; then
    if grep -q "^$key=" "$FILE"; then
      echo "$FILE has a $key line that is not 48 hex characters. Fix or remove that line." >&2
      exit 1
    fi
    echo "$key=$(random_hex)" >>"$FILE"
  fi
done
chmod 600 "$FILE"

echo "$FILE"
