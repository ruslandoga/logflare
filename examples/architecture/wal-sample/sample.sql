-- Run on the metadata publisher only, twice or more per experiment.
-- Replace logflare_pub below if the configured publication differs.
-- Temporary logical slots can disappear or get a new name after reconnection.
-- Correlate the active_pid and slot_name with the intended consumer before comparing.
BEGIN TRANSACTION READ ONLY;

WITH sample AS (
  SELECT clock_timestamp() AS sampled_at,
         CASE WHEN NOT pg_is_in_recovery() THEN pg_current_wal_lsn() END AS wal_head
), activity AS (
  SELECT count(*) AS visible_tables,
         count(t.relid) AS tracked_tables,
         sum(t.n_tup_ins) AS inserts,
         sum(t.n_tup_upd) AS updates,
         sum(t.n_tup_del) AS deletes
  FROM pg_publication_tables AS p
  LEFT JOIN pg_stat_user_tables AS t
    ON p.schemaname = t.schemaname AND p.tablename = t.relname
  WHERE p.pubname = 'logflare_pub'
)
SELECT s.sampled_at, current_database() AS database_name,
       slots.slot_name, slots.active, slots.active_pid, slots.temporary, slots.plugin,
       s.wal_head, slots.restart_lsn, slots.confirmed_flush_lsn,
       pg_wal_lsn_diff(s.wal_head, slots.restart_lsn) AS retained_range_bytes,
       pg_wal_lsn_diff(s.wal_head, slots.confirmed_flush_lsn) AS unconfirmed_range_bytes,
       a.visible_tables, a.tracked_tables, a.inserts, a.updates, a.deletes
FROM sample AS s
CROSS JOIN activity AS a
LEFT JOIN pg_replication_slots AS slots
  ON slots.database = current_database() AND slots.slot_type = 'logical'
ORDER BY slots.slot_name;

ROLLBACK;
