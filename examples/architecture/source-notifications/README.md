# One timer for a source's notifications

From this directory run `elixir test.exs`. This standalone example sends no network requests. Logflare does not start it.

A source currently has four workers that independently sample the same insert count. The example uses one clock and a shared task supervisor. Each configured target gets its own last successful sample and at most one active task. The source reads the counter once per interval. An idle interval starts no tasks.

| Tick | Count | Email | Webhook |
| --- | --- | --- | --- |
| Start | 100 | Start at 100 | Start at 100 |
| First | 103 | Send 3 | Start sending 3 |
| Second | 105 | Send 2 | Still busy |
| Third | 105 | Already current | Send the remaining 2 after the first send completes |

Each counter sample contains an identity and a total. A new identity means the counter restarted. The example counts events recorded since that restart. It cannot recover unsampled events from a previous counter.

Only a return value of `:ok` advances a target. A failed or killed task leaves its previous sample for the next tick. An ambiguous failure can lead to duplicate notifications. This is a scheduling experiment. It keeps neither event bodies nor durable receipts.

## Before connecting to real traffic

Keep the existing plan checks, eligibility, recent-event selection and test sends in channel-specific code. Decide which errors permit retries and what delivery deadlines to enforce. The example assumes a fixed target list, an available task supervisor, a reliable local counter and callbacks with their own timeout. A task that never returns occupies its target indefinitely. A clock restart forgets pending work and supervised tasks may outlive it.

Compare resident memory, concurrent task count and sends per interval on a representative mix of busy and idle sources. For a source with all four channels enabled, one timer saves three persistent workers. It can also start four simultaneous tasks on a busy tick.
