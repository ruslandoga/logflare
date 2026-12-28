#!/usr/bin/env bash
set -euo pipefail

# Run all DDL inside a disposable instance with no host mounts or network.
cd "$(dirname "$0")"
{
  cat sample.sql
  cat <<'SQL'
CREATE TABLE events (id integer PRIMARY KEY);
CREATE PUBLICATION logflare_pub FOR TABLE events;
SELECT * FROM pg_create_logical_replication_slot('example', 'pgoutput', true) \gset
INSERT INTO events VALUES (1);
SQL
  cat sample.sql
} | docker run --rm -i --pull=never --network none --user postgres \
  --tmpfs /var/lib/postgresql/data:mode=1777 \
  -e PGDATA=/var/lib/postgresql/data/sample \
  --entrypoint sh "${PG_IMAGE:-postgres:17}" -ceu '
    initdb --no-locale --auth=trust > /dev/null
    pg_ctl -s -w -o "-c listen_addresses= -c wal_level=logical" start > /dev/null
    trap "pg_ctl -s -m fast -w stop" EXIT
    psql -X -qAt -v ON_ERROR_STOP=1
  ' | awk -F '|' '
    {print}
    NR == 1 {empty = ($3 == "" && $11 == "" && $12 == "" && $13 == 0)}
    NR == 2 {
      slot = ($3 == "example" && $6 == "t" && $7 == "pgoutput")
      distances = ($11 ~ /^[0-9]+$/ && $12 ~ /^[0-9]+$/)
      coverage = ($13 == 1 && $14 == 1)
    }
    END {exit !(NR == 2 && empty && slot && distances && coverage)}
  '
