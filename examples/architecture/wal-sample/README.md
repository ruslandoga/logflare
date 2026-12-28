# Sample WAL distances on the metadata publisher

A quiet publication can share a busy PostgreSQL server. How far is the logical
replication slot behind the current write-ahead log (WAL) position? Does that
distance shrink when a published table changes?

## Check the query in isolation

From the repository root, run this with Docker and a cached official PostgreSQL
image. The check uses a fresh instance in memory, with no host mounts or network.
It samples an empty database, creates a disposable table, publication and
temporary logical slot, writes one row and samples again. It prints both rows and
exits with an error if the slot, WAL distances or table counts are unexpected.

```sh
bash examples/architecture/wal-sample/check.sh
PG_IMAGE=postgres:15 bash examples/architecture/wal-sample/check.sh
```

The first command uses `postgres:17`. The script never pulls an image.

## Inspect a publisher

Check that the publication is called `logflare_pub` or adjust the filter in
`sample.sql`. Use a fresh connection to the primary metadata database with
permission to inspect replication statistics. With the usual PostgreSQL
connection variables set, run this command twice or more.

```sh
psql -X -v ON_ERROR_STOP=1 -f examples/architecture/wal-sample/sample.sql
```

Only `sample.sql` runs here. It opens a read-only transaction and rolls it back.
It never advances a slot or sends acknowledgements.

- Find the consumer by matching its session to `active_pid` and `slot_name`.
  The query lists **all** logical slots in this database. The table counts
  describe the selected publication and repeat for each slot. A slot name
  alone cannot tell you which publication the consumer reads.
- Compare samples on one server and one continuous session. Start again after
  a reconnect, failover or statistics reset. Temporary slots can disappear.
  An empty slot column means no matching slot. A missing WAL distance means
  the corresponding position was unavailable, including on a standby.
- `retained_range_bytes` measures the gap from the slot's restart position
  to the WAL head. `unconfirmed_range_bytes` measures the gap from the
  position confirmed by the consumer. Both are WAL byte ranges. Disk use,
  elapsed time and the point when an application applies a change require
  separate measurements.
- Compare changes in insert, update and delete counters only when the table
  counts match and are positive. These cumulative statistics can lag, cover
  rows excluded by a publication filter and miss activity when tracking is off.

On an isolated test system, sample before and after writes outside the
publication, then after a published write. Look for a repeatable change in
both gaps. Check actual cache invalidation separately before deciding whether
a periodic published write would help.
