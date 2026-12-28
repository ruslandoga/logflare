# A queue that survives a writer restart

This experiment runs outside the application. One process owns a fixed set of ordered ETS tables. Workers can come and go independently.

1. `Ingest.submit/3` transforms each event once, groups compatible destinations and tracks a receipt per request. A blocked copy can retry without resending accepted copies.
2. `Writer.bind/3` binds a queue to one compatible target. Include source and backend for BigQuery. Include backend, event type and day for ClickHouse. Split oversized batches before admission.
3. `StripedBuffer.put_batch/2` reserves payload bytes and writes one row on the current scheduler's stripe. On flush a collector rotates its first stripe and reads matching chunks up to the shared row and byte limits. Only a successful callback removes the selected keys. Other collectors can keep writing to different destinations.

## Reproduce

Run at the repository root. The tests and the two standalone probes use only Elixir. For the two comparisons, compile the project's test dependencies first. They load selected schema and queue functions from this checkout without starting the app.

```sh
dir=examples/architecture/striped-ingest
elixir "$dir/test.exs"
elixir --erl '+S 8' "$dir/bench/overlap.exs"
elixir --erl '+S 8' "$dir/bench/idle.exs"
for size in 1 5 20; do
  BATCH=$size elixir --erl '+S 8' -pa '_build/test/lib/*/ebin' "$dir/bench/head_to_head.exs"
done
elixir --erl '+S 8' -pa '_build/test/lib/*/ebin' "$dir/bench/slow.exs"
```

The main comparison prebuilds 40,960 unique events, fills the queues with eight writers, then drains them in groups of at most 500 events. It checks every ID and empties every data table. The current queue has one startup table, one active pointer table and one generation per key. The one-table control and scheduler stripes run the same batching and admission code. Compare medians from the same run. ETS memory excludes process heaps, off-heap binaries and external storage.

The slow destination experiment runs writers and readers together with an artificial 5 ms pause in one sink. The overlap check adds competing collectors, failed writes and backpressure. The idle check compares polling every empty queue with inspecting its byte counter.

## Limits

- Receipts and waiting copies live with the caller. Bound their memory and settle returned tokens for every affected request. A crash after remote success can replay data. Repeated event IDs are allowed. Ordering is local to a stripe.
- The buffer charges estimated payload size. A killed producer can strand a reservation. No expiry, idle route removal or per-tenant limit across groups is implemented. Polling every empty group is expensive.
- A single in-flight write per key limits parallelism. The owner serializes final deletes. Losing that owner loses the tables. Real adapters still need durable recovery, partial-success handling, encoded byte limits, recent samples and queue-pressure reporting.
