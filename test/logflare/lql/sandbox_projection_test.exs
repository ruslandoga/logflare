defmodule Logflare.Lql.SandboxProjectionTest do
  use ExUnit.Case, async: true
  alias Logflare.Lql.Sandboxed

  test "Selecting a filtered repeated field does not unnest it twice" do
    assert {:ok, sql} =
             Sandboxed.to_sandboxed_sql("s:m.status@status m.status:ok", "logs", :bigquery)

    assert length(Regex.scan(~r/UNNEST/, sql)) == 1
    assert sql =~ "SELECT f1.status AS status"
    assert sql =~ "f1.status ="
  end

  test "Output names come from the original selection rule" do
    for dialect <- [:bigquery, :postgres, :clickhouse] do
      assert {:ok, sql} = Sandboxed.to_sandboxed_sql("s:event_message@summary", "logs", dialect)
      assert sql =~ ~r/event_message"? AS "?summary"?/i
      assert {:ok, sql} = Sandboxed.to_sandboxed_sql("s:*", "logs", dialect)
      assert sql =~ "timestamp"
    end
  end

  test "rejects partial parses when converting an overlong query" do
    assert {:error, _} =
             Sandboxed.to_sandboxed_sql(
               Enum.join(List.duplicate("one", 101), " "),
               "logs",
               :bigquery
             )
  end
end
