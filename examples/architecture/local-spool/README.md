# Optional local spool

Run `elixir examples/architecture/local-spool/test.exs` from the repository root. The tests write to a temporary directory and remove it afterwards. No application processes or cloud credentials are required.

[Disk](disk.ex) needs one private local directory and one serialized caller. Supply one bounded batch of prepared rows grouped by stable destination keys.

```elixir
path = LocalSpool.Disk.append(dir, %{"a" => rows, "b" => rows})
{:ok, _} = LocalSpool.Disk.seal(path)

LocalSpool.Disk.replay(dir, fn key, batch ->
  case write_to_destination(key, batch) do
    :ok -> :ack
    _ -> :retry
  end
end)
```

Append syncs a checksummed file. Seal validates and renames it. Restart also seals intact unfinished files. Corrupt files stay untouched for inspection. Only `:ack` means that the entire destination batch is terminal. After each acknowledgement, an atomic rename publishes the remaining destinations. The final acknowledgement deletes the file.

**Trade-offs.** One file per batch and one rewrite per intermediate acknowledgement suit small fan-outs. A failed live write stays in ETS. Retry through that buffer while it lives and use disk recovery after retiring it. Running both paths together can duplicate work. A lost reply or crash before checkpoint can also duplicate a write. File sync excludes directory metadata. This prototype has no disk quota, interprocess lock, cloud copy or protection against node loss. Use small trusted terms with stable keys. The tests simulate process restarts and damaged files. They do not simulate power loss.
