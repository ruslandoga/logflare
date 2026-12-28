# Account and source cleanup

Run `python3 -B examples/architecture/account-cleanup/test_ledger.py`. All data is synthetic. SQLite allows the examples to exercise transaction rollback and process restarts using the standard library. All provider operations are callbacks.

The source path snapshots the affected table and source token in the transaction that removes the source. The account path records the remote cancellation result before trying the local deletion. After commit a worker can stop sources and attempt storage cleanup without the original account record.

Treat a missing label, a mismatched account or an ambiguous target as a reason to stop. A read failure keeps the job pending. The model assumes one authorized caller and a serialized worker per job. Integration would require stable account and resource identities, provider idempotence, retry limits, auditable review and an atomic ownership check at the time of deletion. Database migrations and live provider calls are outside the example.
