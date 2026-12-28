defmodule Logflare.Sources.SourceRouter.IndexedRoutingTest do
  use ExUnit.Case, async: true
  alias Logflare.Sources.SourceRouter.{Sequential, RulesTree}
  alias Logflare.LogEvent
  alias Logflare.Lql.Rules.FilterRule
  alias Logflare.Rules.Rule

  defp rule(id, op, value, negate \\ false) do
    %Rule{
      id: id,
      lql_filters: [
        %FilterRule{path: "v", operator: op, value: value, modifiers: %{negate: negate}}
      ]
    }
  end

  defp parity(rules, examples) do
    tree = RulesTree.build(rules)

    for {v, expected} <- examples do
      event = %LogEvent{body: %{"v" => v}}
      assert Enum.sort(RulesTree.matching_rule_ids(event, tree)) == expected
      assert for(r <- rules, Sequential.route_with_lql_rules?(event, r), do: r.id) == expected
    end

    tree
  end

  test "list patterns compile before matching and agree with Sequential" do
    tree =
      parity([rule(1, :list_includes_regexp, "^err")], [
        {["warning", "error"], [1]},
        {["warning"], []},
        {["terror"], []}
      ])

    assert [{"v", [{{:list_includes_regexp, %Regex{}}, _}]}] = tree
  end

  test "numeric peers keep both targets, negation and strings remain distinct" do
    rules = [rule(1, :=, 1), rule(2, :=, 1.0), rule(3, :=, 1, true), rule(4, :=, "1")]
    parity(rules, [{1, [1, 2]}, {1.0, [1, 2]}, {"1", [3, 4]}, {1.1, [3]}])
    parity([rule(1, :=, 9_007_199_254_740_993)], [{9_007_199_254_740_992.0, []}])
  end
end
