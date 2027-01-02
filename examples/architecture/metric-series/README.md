# Preserve metric identity before remote write

This experiment accepts prepared gauge and histogram points with a microsecond timestamp. It models the selection step before a VictoriaMetrics or Prometheus remote write. No server or network client is required.

1. Prefer a nonempty explicit metric, then the original metric name, then display text.
2. Use source UUID, an approved scope and a route group as the stable dimensions. Each unknown scope or group shares an “other” bucket. This example bounds a single gauge family at 12 streams per source. A histogram with fixed bounds also emits count, sum and bucket series.
3. Group points by family, dimensions, point kind and millisecond. Keep the latest microsecond before expanding any histogram. Exact timestamp ties use deterministic term bytes. The example counts discarded points.
4. Check label aliases before assigning any values. Reject ambiguous static settings. Incoming labels with a collision are omitted and counted. Reserved source labels use an export prefix for conflicting input. This separate check shows the cost of exporting arbitrary attributes. The bounded stream policy never exports arbitrary attributes.

Assume valid cumulative histogram counts and bounds, distinct family names after normalization and a stable source UUID. This is a per-batch choice. Samples sent in different requests can still collide. The policy can merge unrelated producers into an “other” stream. Review real traffic and dashboards before changing label names.

Run the self-contained examples from the repository root with Elixir.

```sh
elixir examples/architecture/metric-series/test.exs
```
