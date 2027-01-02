# Review ownership of BigQuery project access

This offline example compares decoded policy snapshots. It contains no Google client. The caller supplies a project ID, the exact grant, a confirmed operation ID and both policy versions. Each grant includes a member, a role and any condition.

The example records a receipt only when the acknowledged change adds exactly one unconditional job-user grant to the decoded binding set. A matching receipt, unchanged policy revision and zero remaining users can flag the grant for human review. A receipt never authorizes a removal.

A real integration would have to authenticate and persist the provider response, check unrelated policy fields and distinguish project access from dataset access. The rejection parser accepts a short list of complete messages. Unknown or ambiguous messages require review.

Run the self-contained examples from the repository root with Elixir.

```sh
elixir examples/architecture/project-grants/test.exs
```
