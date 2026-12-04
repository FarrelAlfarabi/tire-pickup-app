#!/bin/bash
# Runs the SQL tests on a throwaway local PostgreSQL 16. Never point this at Supabase.
# Needs: initdb, pg_ctl, psql on PATH (or in /usr/lib/postgresql/16/bin).
set -euo pipefail
cd "$(dirname "$0")/../.."
export PATH="/usr/lib/postgresql/16/bin:$PATH"
DIR=$(mktemp -d)
trap 'pg_ctl -D "$DIR" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT
initdb -D "$DIR" -U postgres >/dev/null
pg_ctl -D "$DIR" -o "-k $DIR -c listen_addresses=''" -l "$DIR/log" start >/dev/null
run() { psql -h "$DIR" -U postgres -d postgres -v ON_ERROR_STOP=1 -q "$@"; }

run -f supabase/tests/stub_local_only.sql
# Supabase gives anon and authenticated full table rights by default. Copy that.
run -c "alter default privileges in schema public grant all on tables to anon, authenticated;
        alter default privileges in schema public grant all on sequences to anon, authenticated;"
run -f supabase/migrations/0001_init.sql
run -f supabase/migrations/0002_security_fixes.sql
run -f supabase/tests/0002_test.sql
echo "-- rollback check"
run -f supabase/rollback/0002_security_fixes_down.sql
run -f supabase/rollback/0001_init_down.sql
echo "Rollbacks ran clean."
