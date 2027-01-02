# When can a standby refill a cache?

This experiment uses PostgreSQL 17, Postgrex and one protected ETS table. The test publication contains a small key-value table with a two-column key. Nothing in the application starts this code.

## Try it

From this directory run the following. The first command needs only Elixir. The other two use disposable, network-isolated Docker containers. Cache the images first. The scripts use `--pull=never`.

```sh
elixir model.exs
docker pull postgres:17
./postgres.sh
export BEAM_IMAGE=hexpm/elixir:1.19.7-erlang-28.5.0.9-debian-trixie-20261123-slim
docker pull "$BEAM_IMAGE"
./live.sh
```

The live check uses compiled Postgrex dependencies under the repo's `_build/dev/lib`. If needed run `mix deps.compile postgrex --include-children` from the repo root or set `CACHE_LAB_LIB` to an absolute directory of compiled dependencies, with an `ebin` folder per application. Use an Elixir image compatible with those BEAM files. The check intentionally terminates two database sessions. Expect PostgreSQL admin shutdown messages followed by the test result.

## Read the three modules in order

1. [Feed](feed.ex) consumes pgoutput through `Postgrex.ReplicationConnection`. At commit it hands both old and new identities to the cache. The cache replies before the feed acknowledges the transaction end LSN. Truncate, unknown changes and transactions exceeding 4,096 key references clear all entries. A new slot creates a new epoch.
2. [Cache](cache.ex) lets callers read ETS directly. On a miss the owner reserves the exact key and records the minimum replay position for its hash bucket. Invalidation removes the entry or reservation and advances that bucket. Publication checks both the original reservation and the replay evidence. An invalidated loader gets a retry signal. A sweep can cancel abandoned work and evict cold entries. The test invokes sweeps manually.
3. [Standby](standby.ex) uses one connection to a known physical standby. It checks [replay progress](https://www.postgresql.org/docs/17/functions-admin.html#FUNCTIONS-RECOVERY-INFO-TABLE) before a fresh [Read Committed](https://www.postgresql.org/docs/17/transaction-iso.html#XACT-READ-COMMITTED) data statement. A previous observation can satisfy another miss on the same connection. Reconnecting clears that observation. A higher target forces another probe. This saves replay queries. The example still pays for the transaction around each read.

Imagine a deletion at position 120. A query that started at 100 loses its reservation. A new miss on that key cannot query a replica at 100. Once replay reaches 120 a fresh read can cache the absence. A later insert cancels that absence. A different key in the same bucket can still hit, but a new miss for it can be refused unnecessarily. More buckets reduce these collisions without retaining one marker per deleted key.

## What the checks establish

- [Model](model.exs) compares fixed bucket counts, exercises idle collection and covers unrelated fills, reset, wrong epochs and late completions.
- [SQL](postgres.sh) pauses a physical standby and makes a writer wait for synchronous replay. It reproduces a decoded commit that a new primary snapshot cannot see yet. It also shows why checking replay after a read cannot fix an old snapshot.
- [Live](live.exs) tests delayed and lagging reads, moves between tenants, deletes, cached absence, rollback, truncate, large writes, shared probes and reconnects. One test reads two rows, commits an update to one, then sends a transactional marker through WAL. After the marker returns, only the unchanged row can be published. The marker leaves key requirements alone.

## Design references and boundaries

The feed follows the [transaction flow in José Valim's Sync](https://github.com/josevalim/sync/blob/ecd2f67d25ff879329dd84f547ff277e2836e302/lib/sync/replication.ex#L75-L222). [Fly.Postgres](https://github.com/superfly/fly_postgres_elixir/blob/v0.3.4/lib/lsn/lsn_reader.ex#L59-L93) shares replay observations using a background reader. Here demand drives the probes. [Sequin's backfill marker](https://github.com/sequinstream/sequin/blob/46ce4e1048437575ce3c40ebb3eb589a4b9e4f27/lib/sequin/runtime/table_reader.ex#L129-L153) inspired the warmup test.

A hit can be stale before the feed processes a write. For an explicit read-after-write guarantee, also check hits against the caller's write or bypass them. A marker orders work in the feed. It cannot establish that a separate database server has replayed the write.

The fixture assumes a complete publication, full replica identity and one verified physical standby sharing the primary's history. It cannot safely share a replay sample across arbitrary replica pools, proxies or failovers. It has no automatic wait policy, periodic heartbeat, logical subscriber support, production memory budget, durable cursor or cluster-wide ordering. A production consumer would have to detect silent stalls and prevent an idle replication slot from retaining WAL indefinitely.
