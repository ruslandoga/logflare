# Handle delivery and recovery during a metadata outage

The first example records a mixed batch. It confirms delivered rows and schedules retries before optional metadata lookups. The count always includes stable source and backend IDs. Metadata can be absent. Confirmation and retry failures still reach the caller.

The second example measures elapsed time through the end of a successful read. It passes only the remaining budget to the database client and caps sleeps at that same deadline. The clock, wait and read are injected, so the tests need no real outage, database or network proxy.

Run the self-contained examples from the repository root with Elixir.

```sh
elixir examples/architecture/metadata-outage/test.exs
```
