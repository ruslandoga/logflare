# Rule invalidation lookup

After a backend edit the cache invalidator needs the distinct source IDs whose rules use it. From this directory use `psql -X -v ON_ERROR_STOP=1 -v backend_id=123 -f plan.sql` against a representative test database. Supply an actual numeric ID. Check both a popular and an infrequently used backend.

The script prints existing indexes, an approximate row count, the table size and the measured plan. It runs a read-only transaction with a three-second statement timeout. EXPLAIN ANALYZE executes the SELECT and consumes database resources.

The adjacent Ecto migration is deliberately outside the migration directory. Consider it only after checking for an equivalent index and measuring the read and write costs. On a disposable database, compare plans and verify identical distinct IDs before, after and following rollback. The candidate uses ordinary Ecto operations. Verify replication and lock impact before proposing it for production.
