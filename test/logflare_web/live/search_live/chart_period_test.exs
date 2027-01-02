defmodule LogflareWeb.Source.SearchLV.ChartPeriodTest do
  use ExUnit.Case, async: true

  alias Logflare.Logs.SearchOperations
  alias Logflare.Lql.Rules
  alias Logflare.Lql.Rules.FilterRule
  alias LogflareWeb.Source.SearchLV

  test "extending the search range preserves a valid chart interval" do
    assert period_for(600, :minute) == :minute
    assert period_for(60, :minute) == :minute
    assert period_for(SearchOperations.max_chart_ticks(), :second) == :second
  end

  test "intervals with zero or too many buckets still adjust" do
    assert period_for(600, :hour) == :second
    assert period_for(SearchOperations.max_chart_ticks() + 1, :second) == :minute
  end

  test "the date picker can still zoom to a finer interval" do
    assert period_for(900, :hour, :auto) == :second
    assert period_for(600, :minute, :auto) == :second
  end

  defp period_for(seconds, period, mode \\ :preserve) do
    start = ~N[2026-01-01 00:00:00]

    range =
      FilterRule.build(
        path: "timestamp",
        operator: :range,
        values: [start, NaiveDateTime.add(start, seconds)]
      )

    [range, Rules.default_chart_rule()]
    |> Rules.put_chart_period(period)
    |> SearchLV.maybe_adjust_chart_period(mode)
    |> Rules.get_chart_period()
  end
end
