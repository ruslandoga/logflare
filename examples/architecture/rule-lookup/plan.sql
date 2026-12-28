-- psql -v backend_id=123 -f plan.sql in a representative read-only environment.
BEGIN READ ONLY;
SET LOCAL statement_timeout = '3s';
SELECT indexname, indexdef FROM pg_indexes
 WHERE schemaname = current_schema() AND tablename = 'rules';
SELECT reltuples, pg_size_pretty(pg_relation_size('rules')) FROM pg_class WHERE oid = 'rules'::regclass;
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
 SELECT DISTINCT source_id FROM rules WHERE backend_id = :backend_id;
ROLLBACK;
