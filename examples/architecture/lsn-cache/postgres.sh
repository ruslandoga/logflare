#!/usr/bin/env bash
# Ephemeral primary and physical standby in one isolated PostgreSQL 17 container.
set -euo pipefail
docker run --rm -i --network none --pull=never --user postgres --entrypoint bash \
  --tmpfs /tmp:rw,size=384m,mode=1777 postgres:17 -s <<'INNER'
set -euo pipefail
export PATH="$(pg_config --bindir):$PATH"
cd /tmp
trap 'tail -20 /tmp/*.log >&2' ERR
initdb -D primary -A trust --no-locale >/dev/null
pg_ctl -D primary -l /tmp/primary.log -o "-p 5432 -k /tmp -c wal_level=logical -c synchronous_commit=local -c synchronous_standby_names=cache_standby -c shared_buffers=16MB" -w start >/dev/null
pg() { psql -XqAt -h /tmp -p "$1" -d postgres -v ON_ERROR_STOP=1 -c "$2"; }
pri() { pg 5432 "$1"; }
rep() { pg 5433 "$1"; }
until_true() {
  for i in $(seq 1 160); do
    if [ "$("$1" "$2")" = t ]; then return 0; fi
    sleep 0.05
  done
  echo "Timed out waiting for $2" >&2
  return 1
}
pri "CREATE TABLE kv(id integer primary key, value text, updated_at integer);
     INSERT INTO kv VALUES (1,'before',11);
     CREATE PUBLICATION cache_pub FOR TABLE kv"
pri "SELECT slot_name FROM pg_create_logical_replication_slot('cache_slot','pgoutput')" >/dev/null
pg_basebackup -d 'host=127.0.0.1 port=5432 user=postgres application_name=cache_standby' -D replica -R -X stream
pg_ctl -D replica -l /tmp/replica.log -o "-p 5433 -k /tmp -c shared_buffers=16MB" -w start >/dev/null
until_true pri "SELECT EXISTS (SELECT FROM pg_stat_replication WHERE sync_state='sync')"
rep "SELECT pg_wal_replay_pause()"
until_true rep "SELECT pg_get_wal_replay_pause_state()='paused'"
# Hold a snapshot across replay with explicit synchronization, without guessing any delay.
mkfifo queries
exec 3<>queries
psql -XqAt -h /tmp -p 5433 -d postgres -v ON_ERROR_STOP=1 <queries >answers 3>&- &
reader=$!
echo 'BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT value FROM kv WHERE id=1;' >&3
until_true rep "SELECT EXISTS (SELECT FROM pg_stat_activity WHERE state='idle in transaction')"
# The writer waits for standby replay after its COMMIT has reached WAL.
pri "SET synchronous_commit='remote_apply'; UPDATE kv SET value='after', updated_at=10 WHERE id=1" >writer 3>&- &
writer=$!
until_true pri "SELECT EXISTS (SELECT FROM pg_stat_activity WHERE wait_event='SyncRep')"
# A pgoutput COMMIT carries flags, the commit LSN, then the end LSN.
frame=$(pri "SELECT xid, encode(substring(data FROM 11 FOR 8),'hex')
  FROM pg_logical_slot_peek_binary_changes('cache_slot',NULL,NULL,'proto_version','1','publication_names','cache_pub')
  WHERE get_byte(data,0)=67")
[[ "$frame" =~ ^[0-9]+\|[0-9a-f]{16}$ ]]
xid=${frame%|*}
hex=${frame#*|}
floor="${hex:0:8}/${hex:8}"
echo "pgoutput delivered xid $xid and end LSN $floor"
# In this freshly created cluster all XIDs belong to epoch zero.
until_true rep "SELECT pg_last_wal_receive_lsn()>='$floor'"
lag=$(rep "SELECT pg_last_wal_receive_lsn()>='$floor', pg_last_wal_replay_lsn()>='$floor', value FROM kv WHERE id=1")
echo "Standby received | replayed | value = $lag"
test "$lag" = 't|f|before'
primary=$(pri "SELECT pg_current_wal_flush_lsn()>='$floor', pg_visible_in_snapshot('$xid'::xid8,pg_current_snapshot()), value FROM kv WHERE id=1")
echo "Primary flushed | xid visible | value = $primary"
test "$primary" = 't|f|before'
rep "SELECT pg_wal_replay_resume()"
wait "$writer"
until_true rep "SELECT pg_last_wal_replay_lsn()>='$floor'"
echo "SELECT pg_last_wal_replay_lsn()>='$floor',value FROM kv WHERE id=1; COMMIT;" >&3
echo '\q' >&3
wait "$reader"
echo "Old snapshot replayed | value = $(tail -1 answers)"
test "$(cat answers)" = $'before\nt|before'
fresh=$(rep "BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY; SELECT pg_last_wal_replay_lsn()>='$floor'; SELECT value,updated_at FROM kv WHERE id=1; COMMIT")
echo "Fresh standby checked first, then read value | updated_at = $(echo "$fresh" | xargs)"
test "$fresh" = $'t\nafter|10'
test "$(pri "SELECT pg_visible_in_snapshot('$xid'::xid8,pg_current_snapshot()), value FROM kv WHERE id=1")" = 't|after'
echo "All PostgreSQL assertions passed"
INNER
