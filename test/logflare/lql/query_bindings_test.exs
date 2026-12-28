defmodule Logflare.Lql.QueryBindingsTest do
  use ExUnit.Case, async: true
  alias Logflare.Sql.SearchBindings
  alias Logflare.Lql.Sandboxed

  test "Positional rendering does not consume quoted tokens or reprocess values" do
    assert {:ok, ~S|SELECT '$1', E'it''s $1', E'?', E'it''s $1' -- $3|} =
             SearchBindings.render(:postgres, "SELECT '$1', $2, $1, $2 -- $3", ["?", "it's $1"])

    assert {:ok, "SELECT '?', 'a?b' /* ? */"} =
             SearchBindings.render(:bigquery, "SELECT '?', ? /* ? */", [
               %{parameterValue: %{value: "a?b"}}
             ])

    assert LogflareWeb.Utils.sql_params_to_sql("SELECT $1", ["one"], :postgres) == "SELECT E'one'"
    assert {:error, _} = SearchBindings.render(:postgres, "SELECT $2", [1])
    assert {:error, _} = SearchBindings.render(:bigquery, "SELECT 1", [1])
  end

  test "Different sandbox filters carry different values" do
    for dialect <- [:bigquery, :postgres] do
      for text <- ["one", "two"] do
        assert {:ok, sql} = Sandboxed.to_sandboxed_sql(~s("#{text}"), "logs", dialect)
        assert sql =~ text
        refute sql =~ ~r/\$\d+|\?/
      end
    end
  end
end
