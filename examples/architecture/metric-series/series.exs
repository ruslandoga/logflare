defmodule MetricSeries.Identity do
  @moduledoc """
  Example tenant policy. Use UUID, a bounded scope name and an approved
  route group. Caller provides a validated metric family. Never derive a label
  name or a new dimension from arbitrary request data.
  """
  @scopes ["worker", "api"]
  @routes ["orders", "accounts", "billing"]

  def labels(%{source_uuid: uuid, body: body}) when is_binary(uuid) and uuid != "" do
    %{
      "source" => uuid,
      "scope" => bucket(body["scope"], "name", @scopes),
      "route_group" => bucket(body["attributes"], "route_group", @routes)
    }
  end

  def labels(_), do: {:drop, :missing_source}

  defp bucket(map, key, allowed) when is_map(map) do
    if map[key] in allowed, do: map[key], else: "other"
  end

  defp bucket(_, _, _), do: "other"

  def upper_bound(sources, families, emitted_series_per_point) do
    sources * families * (length(@scopes) + 1) * (length(@routes) + 1) * emitted_series_per_point
  end
end

defmodule MetricSeries do
  alias MetricSeries.Identity

  def name(body) do
    case Enum.find(
           [body["metric"], body["metric_name"], body["event_message"]],
           &(is_binary(&1) and &1 != "")
         ) do
      nil -> {:drop, :missing_name}
      value -> normalize(value)
    end
  end

  defp normalize(name) do
    name |> String.replace(~r/[^a-zA-Z0-9_]/, "_") |> String.replace(~r/^(?=[0-9])/, "_")
  end

  def attributes(input, reserved) do
    groups = Enum.group_by(input, fn {k, _} -> normalize(k) end)
    {single, ambiguous} = Enum.split_with(groups, fn {_, pairs} -> length(pairs) == 1 end)
    unique = Map.new(single, fn {key, [{_, v}]} -> {key, v} end)

    result =
      Enum.reduce(reserved, unique, fn {k, v}, acc ->
        case Map.fetch(acc, k) do
          :error -> Map.put(acc, k, v)
          {:ok, original} -> acc |> Map.put(free_key(acc, k), original) |> Map.put(k, v)
        end
      end)

    {result, length(ambiguous)}
  end

  defp free_key(map, key) do
    next = "exported_" <> key
    if Map.has_key?(map, next), do: free_key(map, next), else: next
  end

  def static(input) do
    case attributes(input, %{}) do
      {unique, 0} -> {:ok, unique}
      {_, count} -> {:error, {:ambiguous, count}}
    end
  end

  def batch(events) do
    {points, drops} =
      Enum.reduce(events, {%{}, %{}}, fn %{body: body} = event, {points, drops} ->
        with n when is_binary(n) <- name(body),
             labels when is_map(labels) <- Identity.labels(event) do
          us = body["timestamp"]
          key = {n, labels, body["metric_type"], div(us, 1000)}
          candidate = {us, Map.take(body, ~w(value bucket_counts explicit_bounds sum))}

          case Map.fetch(points, key) do
            :error ->
              {Map.put(points, key, candidate), drops}

            {:ok, prev} ->
              {Map.put(points, key, choose(prev, candidate)), count(drops, :same_millisecond)}
          end
        else
          {:drop, reason} -> {points, count(drops, reason)}
        end
      end)

    {Enum.flat_map(points, &expand/1), drops}
  end

  defp count(totals, key), do: Map.update(totals, key, 1, &(&1 + 1))

  defp choose({us, a} = left, {us, b} = right) do
    if :erlang.term_to_binary(a, [:deterministic]) >= :erlang.term_to_binary(b, [:deterministic]),
      do: left,
      else: right
  end

  defp choose(left, right), do: max(left, right)

  defp expand({{name, labels, "gauge", ms}, {_, point}}), do: [{name, labels, ms, point["value"]}]

  defp expand({{name, labels, "histogram", ms}, {_, point}}) do
    totals = Enum.scan(point["bucket_counts"], &+/2)
    bounds = point["explicit_bounds"] ++ ["+Inf"]

    buckets =
      for {limit, count} <- Enum.zip(bounds, totals),
          do: {name <> "_bucket", Map.put(labels, "le", to_string(limit)), ms, count}

    [
      {name <> "_sum", labels, ms, point["sum"]},
      {name <> "_count", labels, ms, List.last(totals)} | buckets
    ]
  end
end
