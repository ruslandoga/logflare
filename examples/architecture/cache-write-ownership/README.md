# Track who owns a cache write

Three independent experiments use ETS or a local Agent. No application process starts. The examples assume ordinary string or integer key data.

- A replica refresh compares the selected key, write ID, value and expiry in a single ETS operation. It renews only a matching value.
- A peer import uses insert-if-absent. Each writer stamps its entry with a fresh reference, so a canceled import can delete only its own work.
- A shared owner changes the generation on invalidation. A failed deletion leaves a record that readers cannot serve. If the owner is unavailable, callers retry against the database.

The agent serializes every operation. The experiment has no cross-node consensus, failover or memory reclamation. A production design would need one owner for every relevant write and a safe procedure for changing owners.

Run the self-contained examples from the repository root with Elixir.

```sh
elixir examples/architecture/cache-write-ownership/test.exs
```
