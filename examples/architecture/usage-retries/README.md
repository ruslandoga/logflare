# Retry one usage increment at a time

Run `python3 -B examples/architecture/usage-retries/test_ledger.py`. Python's standard SQLite module supplies transactions and a real file to reopen. The fake billing provider records accepted operations by token. No credentials are needed.

For one source and subscription item, accepted usage can increase while a pending operation waits for confirmation. The next tick must reuse the same quantity, timestamp and token. Only a matching confirmation moves the confirmed total. A tick beyond the supplied retry horizon stops for reconciliation.

This example leaves out billing periods, deduplication at admission, refunds, metering reconciliation and the production write path. For Logflare, store the state with durable usage records and serialize changes to the subscription item. The example does not add a database to Logflare.
