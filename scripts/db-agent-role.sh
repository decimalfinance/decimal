#!/usr/bin/env bash
# Give a database to the agent role, usdc_ops_agent.
#
# The bench, the tests and the evals connect as usdc_ops_agent, never as the dev
# role usdc_ops. A role's password is cluster-wide, so this keeps an agent's
# session from ever needing, or moving, the password the dev API runs on.
#
#   - Creates usdc_ops_agent if it is missing (LOGIN, not a superuser), with
#     DECIMAL_AGENT_DB_PASSWORD from this machine's file (db-password.sh).
#   - Makes it the owner of the database, its public and approval schemas,
#     and every table, view, sequence, function and type in them, so the
#     schema files and the tests' TRUNCATE run as it.
#
# Everything goes through the container's own socket as the superuser, so it
# needs no password. Idempotent: it re-runs on every make bench and make test.
# It refuses usdc_ops_local, which stays the dev role's.
#
# Usage: scripts/db-agent-role.sh <db>
set -euo pipefail

DB="${1:?usage: db-agent-role.sh <db>}"
if [[ "$DB" == "usdc_ops_local" ]]; then
  echo "db-agent-role.sh: usdc_ops_local belongs to the dev role; refusing." >&2
  exit 2
fi
if [[ ! "$DB" =~ ^[a-z_][a-z0-9_]*$ ]]; then
  echo "db-agent-role.sh: '$DB' is not a plain database name." >&2
  exit 2
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMPOSE="$ROOT/scripts/compose.sh"
# shellcheck disable=SC1090
source "$("$ROOT/scripts/db-password.sh")"

as_superuser() { "$COMPOSE" exec -T -e PGOPTIONS='-c client_min_messages=warning' postgres psql -v ON_ERROR_STOP=1 -qAt -U usdc_ops "$@"; }

# The password goes over stdin, never on a command line.
as_superuser -d postgres >/dev/null <<SQL
SELECT 'CREATE ROLE usdc_ops_agent LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE'
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'usdc_ops_agent') \gexec
ALTER ROLE usdc_ops_agent WITH LOGIN PASSWORD '${DECIMAL_AGENT_DB_PASSWORD}';
ALTER DATABASE ${DB} OWNER TO usdc_ops_agent;
SQL

as_superuser -d "$DB" >/dev/null <<'SQL'
DO $$
DECLARE
  agent oid := 'usdc_ops_agent'::regrole;
  r record;
BEGIN
  FOR r IN
    SELECT nspname FROM pg_namespace
     WHERE nspname IN ('public', 'approval') AND nspowner <> agent
  LOOP
    EXECUTE format('ALTER SCHEMA %I OWNER TO usdc_ops_agent', r.nspname);
  END LOOP;

  -- Relations. A sequence a column owns moves with its table, and an
  -- extension's objects stay the extension's.
  FOR r IN
    SELECT c.oid::regclass AS name, c.relkind
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname IN ('public', 'approval')
       AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f')
       AND c.relowner <> agent
       AND NOT EXISTS (SELECT 1 FROM pg_depend d
                        WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
                          AND d.deptype IN ('a', 'i', 'e'))
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO usdc_ops_agent',
      CASE r.relkind WHEN 'S' THEN 'SEQUENCE' WHEN 'v' THEN 'VIEW'
                     WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'f' THEN 'FOREIGN TABLE'
                     ELSE 'TABLE' END,
      r.name);
  END LOOP;

  FOR r IN
    SELECT p.oid::regprocedure AS sig, p.prokind
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname IN ('public', 'approval')
       AND p.proowner <> agent
       AND NOT EXISTS (SELECT 1 FROM pg_depend d
                        WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                          AND d.deptype = 'e')
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO usdc_ops_agent',
      CASE r.prokind WHEN 'p' THEN 'PROCEDURE' WHEN 'a' THEN 'AGGREGATE' ELSE 'FUNCTION' END,
      r.sig);
  END LOOP;

  -- Enums, domains, ranges and standalone composite types. A table's row type
  -- and every array type move with what they belong to.
  FOR r IN
    SELECT t.oid::regtype AS name, t.typtype
      FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
     WHERE n.nspname IN ('public', 'approval')
       AND t.typowner <> agent
       AND t.typcategory <> 'A'
       AND (t.typtype IN ('e', 'd', 'r')
            OR (t.typtype = 'c' AND EXISTS (SELECT 1 FROM pg_class c
                                             WHERE c.oid = t.typrelid AND c.relkind = 'c')))
       AND NOT EXISTS (SELECT 1 FROM pg_depend d
                        WHERE d.classid = 'pg_type'::regclass AND d.objid = t.oid
                          AND d.deptype IN ('e', 'i'))
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO usdc_ops_agent',
      CASE r.typtype WHEN 'd' THEN 'DOMAIN' ELSE 'TYPE' END, r.name);
  END LOOP;
END $$;
SQL
