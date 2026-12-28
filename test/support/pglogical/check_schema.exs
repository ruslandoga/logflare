# Check application DDL before the integration fixtures drop the migrated tables.
# Publications, subscriptions and replica identity are local to each node.
import ExUnit.Assertions

{:ok, _} = Application.ensure_all_started(:postgrex)

connect = fn key ->
  opts = key |> System.fetch_env!() |> Ecto.Repo.Supervisor.parse_url()
  {:ok, conn} = Postgrex.start_link(opts)
  conn
end

primary = connect.("PGLOGICAL_PRIMARY_URL")
replica = connect.("PGLOGICAL_REPLICA_URL")

sql = """
WITH tables AS (
  SELECT oid, relname FROM pg_class
  WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'p')
)
SELECT 'column', t.relname, a.attname,
       json_build_array(a.attnum, format_type(a.atttypid, a.atttypmod), a.attnotnull,
                        a.attidentity, a.attgenerated, pg_get_expr(d.adbin, d.adrelid))::text
FROM tables t
JOIN pg_attribute a ON a.attrelid = t.oid
LEFT JOIN pg_attrdef d ON d.adrelid = t.oid AND d.adnum = a.attnum
WHERE a.attnum > 0 AND NOT a.attisdropped
UNION ALL
SELECT 'constraint', t.relname, c.conname, pg_get_constraintdef(c.oid)
FROM tables t
JOIN pg_constraint c ON c.conrelid = t.oid
UNION ALL
SELECT 'index', tablename, indexname, indexdef
FROM pg_indexes WHERE schemaname = 'public'
"""

snapshot = fn conn -> Postgrex.query!(conn, sql, []).rows |> MapSet.new() end
expected = snapshot.(primary)
assert Enum.any?(expected, &match?(["column", "sources", _, _], &1))

Logflare.TestUtils.retry_assert([duration: 30_000, sleep: 250], fn ->
  actual = snapshot.(replica)
  missing = MapSet.difference(expected, actual)
  extra = MapSet.difference(actual, expected)
  assert Enum.empty?(missing), "Missing on replica: #{inspect(Enum.take(missing, 10))}"
  assert Enum.empty?(extra), "Unexpected on replica: #{inspect(Enum.take(extra, 10))}"
end)
