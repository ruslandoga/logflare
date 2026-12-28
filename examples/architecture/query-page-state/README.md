# Publish one complete query page at a time

This is an isolated model of a query editor with asynchronous pagination. The editor can contain unsaved text. The visible result stores the exact query, backend, user and token used to produce those rows. A request ID distinguishes obsolete completions, even for the same SQL text.

A new execution replaces the visible pages only on success. A failure leaves the last successful result available. The caller must reset state immediately on any account change and communicate which query produced the displayed rows. Authorization still belongs at the server boundary.

Run the self-contained examples from the repository root with Elixir.

```sh
elixir examples/architecture/query-page-state/test.exs
```
