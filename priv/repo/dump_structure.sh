#!/usr/bin/env bash
# Regenerates priv/repo/structure.sql: loads the committed snapshot into a scratch database,
# runs every newer migration on top and dumps the result. CI runs this same script and fails
# when the committed file differs from its output.
#
#   priv/repo/dump_structure.sh
#
# Needs PostgreSQL 15 client tools first on PATH (CI uses the same major version, so the dump
# is byte-identical). Point STRUCTURE_DATABASE_URL at a database the script may drop and
# recreate; it defaults to glific_structure on the local server.
set -euo pipefail

cd "$(dirname "$0")/../.."

pg_major=$(pg_dump --version | sed -E 's/^pg_dump \(PostgreSQL\) ([0-9]+).*/\1/')
if [ "$pg_major" != "15" ]; then
  echo "Found pg_dump $pg_major; structure.sql must be dumped with PostgreSQL 15 client tools." >&2
  echo "Put them first on PATH, e.g. PATH=/opt/homebrew/opt/postgresql@15/bin:\$PATH $0" >&2
  exit 1
fi

export MIX_ENV=test
export DATABASE_URL="${STRUCTURE_DATABASE_URL:-ecto://postgres:postgres@127.0.0.1:5432/glific_structure}"
export READ_REPLICA_DATABASE_URL="$DATABASE_URL"

mix do ecto.drop --quiet + ecto.create --quiet + ecto.load --quiet + ecto.migrate --quiet + ecto.dump --quiet
mix ecto.drop --quiet

# Server/client version comments and pg_dump's per-run \restrict keys differ between machines.
awk '/^-- Dumped (from|by) |^\\(un)?restrict / { skip = 1; next }
  skip && /^$/ { skip = 0; next }
  { skip = 0; print }' priv/repo/structure.sql >priv/repo/structure.sql.tmp
mv priv/repo/structure.sql.tmp priv/repo/structure.sql
