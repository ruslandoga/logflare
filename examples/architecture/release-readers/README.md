# Check source type compatibility before a rolling release

From the repository root, use a development build with Ecto compiled. If
needed, fetch the project dependencies and run `MIX_ENV=dev mix deps.compile ecto`
first. The check itself needs no running application, database or Git tags.

```sh
elixir -pa _build/dev/lib/ecto/ebin examples/architecture/release-readers/check.exs
```

The example asks whether a writer can provision an `alerts` system source
while older nodes may still read the same account. The fixtures capture the
`system_source_type` field declarations in `lib/logflare/sources/source.ex`.
They run with the checkout's Ecto and `Logflare.Ecto.OpenEnum` codecs.

| Releases sampled | Field type | Declared values |
| --- | --- | --- |
| v1.57.0 and v1.57.1 | `Ecto.Enum` | metrics, logs, traces |
| v1.57.2 through v1.57.4 | `OpenEnum` | metrics, logs, traces, alerts |

`provision/4` checks that the writer accepts the proposed value and every
reader can load the resulting list. Include jobs and allowed rollback targets
in the reader list. An empty list or an unrecognized release pauses the write.
An incomplete list that silently omits an older node can still give a false
approval.

Once an `alerts` row exists, stopping new writes leaves that row in place.
Among these samples, v1.57.2 is the earliest reader that can decode the list.
Use `can_list?/2` to check a candidate rollback against all stored types.

This example checks field decoding and casting. An open enum can load an
unknown type as a tagged value. Verify that downstream code handles it.
Exercise listing and editing an account with mixed application versions in
staging before changing the deployment process.
