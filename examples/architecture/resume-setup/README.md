# Resume interrupted Supabase setup

Run the example from the repository root with Elixir. It requires no services
or Mix dependencies.

```sh
elixir examples/architecture/resume-setup/check.exs
```

`Logflare.SingleTenant` creates default sources when the source count is zero
and does the same for endpoints. A crash after creating the first source
leaves a nonzero count, so a retry skips the remaining sources. Creating
every missing default on every startup would bring back resources the owner
deleted later.

The example gives each tenant an explicit setup marker. The rows stand in
for the nine sources and two endpoints supplied with Supabase mode. The
tests interrupt the loop after each write, including the last one before
the completion marker.

| Marker | Action |
| --- | --- |
| `seeding` | Insert each missing default and keep existing data. Record completion after the last resource. |
| `complete` | Leave every row alone, including any gaps. |
| `unknown` | Ask an operator to review the installation before writing. |

## What a real installer would need

Persist `seeding` before creating the first resource on a known fresh install.
Keep the same version of the defaults through retries. Serialize installers
per tenant and enforce uniqueness for each tenant, resource kind and name.
Persist each insert atomically, then record completion only after verifying
the intended resources exist. Treat an absent or unreliable marker on an
existing installation as `unknown`.

The example models a restart by passing the saved map into the next call.
It cannot test database durability, competing installers, or whether
processes started during source creation recover after a crash.
