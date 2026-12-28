defmodule Logflare.Lql.SearchSemanticsTest do
  use ExUnit.Case, async: true
  import Ecto.Query
  alias Logflare.Logs.{SearchOperation, SearchOperations}
  alias Logflare.Lql
  alias Logflare.Lql.{Parser, Rules}

  defp plan(query) do
    {query, _, values} = Ecto.Adapter.Queryable.plan_query(:all, Ecto.Adapters.Postgres, query)
    {IO.iodata_to_binary(Ecto.Adapters.Postgres.Connection.all(query)), values}
  end

  defp filter(text, dialect) do
    {:ok, rules} = Parser.parse(text)

    from(t in "events", select: t.timestamp)
    |> Lql.apply_filter_rules(rules, dialect: dialect)
    |> plan()
  end

  test "Both chart aggregates retain the original bounds on the same field" do
    {:ok, rules} = Parser.parse("m.latency:50..200 c:{avg,max}(m.latency)")

    for backend <- [:postgres, :bigquery], keys <- [[:avg, :max], [:max, :avg]] do
      charts =
        Enum.sort_by(
          Rules.get_chart_rules(rules),
          &Enum.find_index(keys, fn key -> key == &1.aggregate end)
        )

      op =
        struct(SearchOperation,
          query: from(t in "events"),
          chart_rules: charts,
          lql_meta_and_msg_filters: Rules.get_filter_rules(rules),
          backend_type: backend
        )

      {sql, args} = plan(SearchOperations.apply_numeric_aggs(op, keys).query)
      assert sql =~ "BETWEEN"
      assert Enum.take(args, -2) == [50, 200]
      assert String.downcase(sql) =~ "avg("
      assert String.downcase(sql) =~ "max("

      if backend == :postgres do
        refute sql =~ "metadata_latency"
        assert sql =~ ~s|"body" #>>|
        assert sql =~ "::double precision"
        assert Enum.count(args, &(&1 == ["metadata", "latency"])) == 3
      else
        assert length(Regex.scan(~r/UNNEST/, sql)) == 1
      end
    end
  end

  test "Negation wraps the inclusive range in each dialect" do
    for backend <- [:bigquery, :postgres, :clickhouse] do
      {positive, _} = filter("m.latency:10..20", backend)
      {negative, args} = filter("-m.latency:10..20", backend)
      refute positive =~ "NOT"
      assert negative =~ ~r/NOT .*BETWEEN/
      assert Enum.take(args, -2) == [10, 20]
    end
  end

  test "Alternatives inside one clause, independent message outside it" do
    for prefix <- ["metadata", "m"] do
      text = "#{prefix}.level:notice..warning boom"
      {:ok, [level, _]} = Parser.parse(text)
      assert level.values == ["notice", "warning"]
      assert Lql.encode!([level]) == "m.level:notice..warning"

      for dialect <- [:clickhouse, :bigquery, :postgres] do
        {sql, values} = filter(text, dialect)
        assert sql =~ " OR "
        assert sql =~ " AND "
        assert Enum.sort(Enum.filter(values, &is_binary/1)) == ["boom", "notice", "warning"]
      end
    end

    assert {:ok, [%{values: ["notice", "warning"]}]} =
             Parser.parse("m.level:notice..warning", %{"metadata.level" => :string})
  end

  test "Both event routers understand a level range and preserve other clauses" do
    alias Logflare.Sources.SourceRouter.{Sequential, RulesTree}

    for negate <- ["", "-"] do
      {:ok, filters} = Parser.parse("#{negate}m.level:notice..warning boom")
      rule = struct(Logflare.Rules.Rule, id: 7, lql_filters: filters)
      tree = RulesTree.build([rule])

      for level <- ~w(info notice warning error), message <- ~w(boom ignored) do
        event =
          struct(Logflare.LogEvent,
            body: %{"metadata" => %{"level" => level}, "event_message" => message}
          )

        expected = level in ["notice", "warning"] == (negate == "") and message == "boom"
        assert Sequential.route_with_lql_rules?(event, rule) == expected
        assert RulesTree.matching_rule_ids(event, tree) == [7] == expected
      end
    end
  end

  test "Selection and comparison use a bound JSONB path" do
    {:ok, rules} = Parser.parse("s:m.status@status m.status:ok")

    {sql, values} =
      from(t in "events", select: %{}) |> Lql.apply_rules(rules, dialect: :postgres) |> plan()

    assert sql =~ ~s|AS "status"|
    assert length(Regex.scan(~r/#>>/, sql)) == 2
    assert values == [["metadata", "status"], ["metadata", "status"], "ok"]
  end

  test "Both parser modes consume all clauses" do
    text = Enum.join(List.duplicate("hello", 100), " ")

    for parse <- [&Parser.parse/1, &Parser.parse(&1, %{"event_message" => :string})] do
      assert {:ok, rules} = parse.(text)
      assert length(rules) == 100
      assert {:error, reason} = parse.(text <> " extra")
      assert reason =~ "extra"
    end
  end

  test "Quoted text survives re-encoding, unquoted comparisons remain typed" do
    for quoted <- [~s("0012"), ~s("false"), ~s(~"0012")] do
      assert {:ok, [rule]} = Parser.parse(quoted)
      assert is_binary(rule.value)
      assert Lql.encode!([rule]) == quoted
    end

    assert {:ok, [%{value: 12}]} = Parser.parse("m.id:12")
  end

  test "Wildcard characters are literal in both kinds of PostgreSQL search" do
    for text <- ["a_b", "90%"] do
      {sql, [^text]} = filter(~s("#{text}"), :postgres)
      assert sql =~ "strpos("
      rule = %Rules.FilterRule{path: "metadata.message", operator: :string_contains, value: text}

      {sql, [_, ^text]} =
        from(t in "events", select: t.id)
        |> Lql.apply_filter_rules([rule], dialect: :postgres)
        |> plan()

      assert sql =~ "strpos("
    end
  end

  test "UTC offsets use one sign" do
    for {seconds, expected} <- [
          {-12600, "-03:30"},
          {-1800, "-00:30"},
          {20700, "+05:45"},
          {0, "+00:00"},
          {-36000, "-10:00"}
        ] do
      assert Logflare.DateTimeUtils.humanize_timezone_offset(seconds) == expected
    end
  end
end
