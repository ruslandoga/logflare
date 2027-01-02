Code.require_file("series.exs", __DIR__)
ExUnit.start()

defmodule MetricSeriesTest do
  use ExUnit.Case, async: true
  alias MetricSeries.Identity
  defp metric(body), do: %{source_uuid: "id", source_name: "original", body: body}

  test "the raw name survives a display edit, and an explicit metric takes priority" do
    for field <- [nil, ""], message <- ["A", "B"] do
      assert MetricSeries.name(%{
               "metric" => field,
               "metric_name" => "queue.depth",
               "event_message" => message
             }) == "queue_depth"
    end

    assert MetricSeries.name(%{"metric" => "chosen", "metric_name" => "original"}) == "chosen"
  end

  test "the newest complete histogram or gauge wins before expansion" do
    for kind <- ["gauge", "histogram"] do
      make = fn ts, value ->
        metric(%{
          "metric_name" => "q",
          "metric_type" => kind,
          "timestamp" => ts,
          "value" => value,
          "bucket_counts" => [value, 1],
          "explicit_bounds" => [10],
          "sum" => value * 3
        })
      end

      a = make.(1_000_100, 11)
      b = make.(1_000_900, 22)
      {rows, %{}} = MetricSeries.batch([b])
      assert {^rows, %{same_millisecond: 1}} = MetricSeries.batch([a, b])
      assert {^rows, %{same_millisecond: 1}} = MetricSeries.batch([b, a])
      assert Enum.all?(rows, fn {_, _, ms, _} -> ms == 1000 end)

      if kind == "histogram" do
        assert [
                 {"q_sum", _, _, 66},
                 {"q_count", _, _, 23},
                 {"q_bucket", _, _, 22},
                 {"q_bucket", _, _, 23}
               ] = rows
      end

      c = make.(1_000_900, 33)
      assert MetricSeries.batch([b, c]) == MetricSeries.batch([c, b])
    end
  end

  test "renames are stable and two approved scopes stay distinct within the budget" do
    base = metric(%{"scope" => %{"name" => "api"}})
    assert Identity.labels(base) == Identity.labels(%{base | source_name: "renamed"})

    labels =
      for scope <- ["worker", "api", "unknown", "other"],
          route <- ["billing", "orders", "accounts", "other", "another"] do
        Identity.labels(
          metric(%{"scope" => %{"name" => scope}, "attributes" => %{"route_group" => route}})
        )
      end

    assert MapSet.size(MapSet.new(labels)) == Identity.upper_bound(1, 1, 1)
    assert Identity.upper_bound(1, 1, 1) == 12
    assert Identity.labels(%{base | source_uuid: nil}) == {:drop, :missing_source}
  end

  test "two aliases cannot silently overwrite each other or the source" do
    attrs = [{"a.b", 1}, {"a_b", 2}, {"source", "input"}, {"exported_source", "other"}]

    for pairs <- [attrs, Enum.reverse(attrs)] do
      assert {:error, {:ambiguous, 1}} = MetricSeries.static(pairs)

      assert {%{
                "source" => "id",
                "exported_source" => "other",
                "exported_exported_source" => "input"
              } = labels, 1} = MetricSeries.attributes(pairs, %{"source" => "id"})

      refute Map.has_key?(labels, "a_b")
    end
  end
end
