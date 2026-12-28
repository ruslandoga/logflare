# Recover backend state after delayed or missed notifications

This example accepts callbacks for the database and the local worker registry. A save notification carries only an ID. The per-backend lock must cover the authoritative read and the local apply. Each retry takes the same path.

A sweep reads a fixed upper bound and pages in ascending order by save time and ID. Pass the previous successful upper bound minus a lookback as the next lower bound. Retain failed IDs until they succeed, even if they leave the window. The page reader must enforce the requested bounds and ordering.

A separate pass over local process IDs detects missed deletions. Only an authoritative missing row permits a stop. The registry must compare the observed PID to the current PID before stopping it. The caller supplies a bounded slice and schedules subsequent slices. No application supervision tree or network service starts in these tests.

Run the self-contained examples from the repository root with Elixir.

```sh
elixir examples/architecture/backend-recovery/test.exs
```
