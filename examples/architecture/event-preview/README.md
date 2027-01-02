# Preview one event

This developer example asks where a mapped log event would go with a proposed source configuration. It runs locally with synthetic values. It needs a compiled Logflare project and its development dependencies.

From the repository root, run the example and its tests in separate VMs.

```sh
mix run --no-start examples/architecture/event-preview/example.exs --show
mix run --no-start examples/architecture/event-preview/test.exs
```

The example copies `metadata.tier` into `metadata.plan`, removes `metadata.debug` and matches rule 42. The report lists four intended handoffs.

| Path | Destination | Why |
| --- | --- | --- |
| System | Legacy default | Every kept event takes the system path. |
| Account default | Backend 20 | A direct attachment to the same backend adds no extra copy. |
| Attachment | Backend 30 | The source explicitly includes this backend. |
| Rule 42 | Backend 30 | The copied plan matches `m.plan:gold`. A rule adds a separate copy. |

Change the synthetic tier to `drop` in `example.exs`. The copied plan now matches the source drop filter and the preview stops before dispatch. Set `metadata.internal` to the boolean `true` on the original event to see the default-only directive block both paths to backend 30. The rule still matches.

## Inputs and limits

Pass a valid, fresh `LogEvent` and a complete fixture like `PreviewFixture.config/0` to `EventPreview.run/2`. The event starts after mapping. Supply a source with parsed drop filters, routing rules with unique integer IDs and parsed filters, and the source's own backend IDs and records. Use the current configuration for a proposed edit. This example trusts its inputs.

- `system` is the resolved system backend. Use `nil` for the legacy queue or `:unknown` if you lack the answer.
- `compiled` is the compiled enrichment configuration. Use `nil` for no rules or `:unknown` when unavailable.
- `schema` is a BigQuery TableSchema, `:disabled` or `:unknown`. Validation also respects the source's schema setting.
- Configured key-value lookups stop evaluation with `:unknown`. An unavailable backend or a rule targeting another source marks just that path unknown.
- A path's `:selected` status predicts an intended handoff. Queue availability, backend-specific processing, future replay settings and remote acceptance remain outside the preview.

The preview calls the existing event transforms, validators, directive helpers and routing matchers. It does not start Logflare, read a cache, queue an event or retain the sample. Changes identify paths without returning field values. Use synthetic inputs because even field names can be sensitive.

The test alone runs the real ingestion path with fixture lookups, inert counters and a queue recorder in a separate VM. It compares the four predicted handoffs, including rule IDs, with the recorded ones. The example mirrors destination selection, so maintain that comparison when routing policy changes.
