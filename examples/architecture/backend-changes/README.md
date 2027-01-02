# Decide what a backend edit needs

Run `elixir examples/architecture/backend-changes/test.exs` with no application boot.

The example operates on snapshots of committed state. Normalize both configurations before comparing them. A connection change replaces the runtime. A batching change swaps the pipeline. Other recognized runtime options can refresh in place. A route metadata edit avoids a restart. A swap must also load current runtime values.

The origin emits a source link change even if it has no local source worker. A subscriber reloads the desired links and rule destinations, then applies only the local difference. A starting source needs a follow-up check. A new provision attempt has its own identity. Only the matching success can enable a drain.

The functions return actions or use injected callbacks. Integrating these decisions requires local serialization of state changes, a durable policy for missed notifications and a decision about events queued under previous settings. Do not send previously accepted data to a different destination without an explicit cutover policy.
