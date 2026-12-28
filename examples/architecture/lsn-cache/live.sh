#!/usr/bin/env bash
set -euo pipefail
lab=$(cd "$(dirname "$0")" && pwd)
lib=$(cd "${CACHE_LAB_LIB:-$lab/../../../_build/dev/lib}" && pwd)
beam=${BEAM_IMAGE:-elixir:1.19-otp-28}
pg=$(docker run -d --rm --network none --pull=never --tmpfs /tmp:rw,size=384m,mode=1777 \
  --user postgres --entrypoint sleep postgres:17 300)
trap 'docker stop -t 2 "$pg" >/dev/null' EXIT
docker exec -i "$pg" bash -s <<'INNER'
set -euo pipefail
export PATH="$(pg_config --bindir):$PATH"
cd /tmp
initdb -D primary -A trust --no-locale >/dev/null
pg_ctl -D primary -l /tmp/primary.log -o "-p 5432 -k /tmp -c wal_level=logical -c shared_buffers=16MB" -w start >/dev/null
psql -q -X -h /tmp -v ON_ERROR_STOP=1 -d postgres <<'SQL'
CREATE TABLE kv(tenant integer, k integer, payload text NOT NULL, PRIMARY KEY (tenant,k));
ALTER TABLE kv REPLICA IDENTITY FULL;
INSERT INTO kv VALUES (1,123,'old'),(1,234,'keep'),(2,123,'other');
CREATE PUBLICATION cache_pub FOR TABLE kv;
SQL
pg_basebackup -d 'host=127.0.0.1 port=5432 user=postgres' -D replica -R -X stream
pg_ctl -D replica -l /tmp/replica.log -o "-p 5433 -k /tmp -c shared_buffers=16MB" -w start >/dev/null
INNER
docker run --rm --pull=never --network "container:$pg" \
  -v "$lib:/deps:ro" -v "$lab:/lab:ro" -w /lab "$beam" \
  elixir --erl '+S 2:2' -pa '/deps/*/ebin' live.exs
