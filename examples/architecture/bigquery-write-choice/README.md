# Keep explicit BigQuery writer preferences during rollout

This executable example models a future three-state source preference. Existing rows keep their values. New records with an omitted choice inherit the rollout setting. A rollback converts only inherited rows to streaming inserts.

| Stored choice | Rollout disabled | Rollout enabled |
|---|---|---|
| false | Streaming inserts | Streaming inserts |
| true | Storage Write API | Storage Write API |
| unset | Streaming inserts | Storage Write API |

No migration runs. An implementation would first deploy readers that understand an unset choice, then make the column nullable, remove the application and database defaults, and allow new sources to inherit. Never bulk-clear existing false values. During rollback, switch default writes back to false and fill remaining nulls before restoring a two-state reader. Verify behavior on a disposable publisher and subscriber. A rollout that already erased historical opt-outs needs separate backup or audit evidence.

Run the self-contained examples from the repository root with Elixir.

```sh
elixir examples/architecture/bigquery-write-choice/test.exs
```
