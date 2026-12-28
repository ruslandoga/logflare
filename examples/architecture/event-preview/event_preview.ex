defmodule Logflare.Examples.EventPreview do
  @moduledoc """
  Explains one mapped event with an explicit source and routing snapshot.
  Returns field paths and routing decisions, without the event body.
  """

  alias Logflare.Backends
  alias Logflare.Backends.Backend
  alias Logflare.LogEvent
  alias Logflare.Logs.Validators.BigQuerySchemaChange
  alias Logflare.Rules.Rule
  alias Logflare.Sources
  alias Logflare.Sources.SourceRouter.RulesTree
  alias Logflare.Sources.SourceRouter.Sequential

  def run(
        %LogEvent{valid: true, drop: false, via_rule_id: nil} = event,
        %{source: source} = config
      ) do
    copied = LogEvent.apply_copy_fields(event, source)

    cond do
      drop?(copied, source) ->
        result(:dropped, :drop_lql, event, copied)

      future?(copied) ->
        result(:dropped, :future_timestamp, event, copied)

      source.transform_key_values not in [nil, ""] or
          source.transform_key_values_parsed not in [nil, []] ->
        result(:unknown, :key_values_required, event, copied)

      config.compiled == :unknown ->
        result(:unknown, :enrichment_rules_required, event, copied)

      true ->
        {:ok, transformed} = LogEvent.transform_cached(copied, source, config.compiled)

        case validate(transformed, config) do
          :unknown ->
            result(:unknown, :schema_required, event, transformed)

          :invalid ->
            result(:rejected, :schema_mismatch, event, transformed)

          :ok ->
            final = LogEvent.apply_custom_event_message(transformed, source)
            result(:kept, :passed_filters, event, final) |> route(final, config)
        end
    end
  end

  defp drop?(_, %{drop_lql_string: s}) when s in [nil, ""], do: false
  defp drop?(_, %{drop_lql_filters: []}), do: false

  defp drop?(event, source),
    do: Sequential.route_with_lql_rules?(event, %Rule{lql_filters: source.drop_lql_filters})

  defp future?(%{body: %{"timestamp" => us}}),
    do: us > System.system_time(:microsecond) + Backends.max_future_event_us()

  defp future?(_), do: false

  defp validate(_, %{source: %{validate_schema: false}}), do: :ok
  defp validate(_, %{schema: :disabled}), do: :ok
  defp validate(_, %{schema: :unknown}), do: :unknown

  defp validate(event, config) do
    if BigQuerySchemaChange.valid?(event.body, config.schema), do: :ok, else: :invalid
  end

  defp result(status, reason, before, after_event) do
    %{
      status: status,
      reason: reason,
      changes: changes(before.body, after_event.body, []),
      matching_rules: :not_evaluated,
      paths: []
    }
  end

  defp changes(before, current, prefix) do
    (Map.keys(before) ++ Map.keys(current))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      path = prefix ++ [key]

      case {Map.fetch(before, key), Map.fetch(current, key)} do
        {a, a} -> []
        {:error, _} -> [{:added, path}]
        {_, :error} -> [{:removed, path}]
        {{:ok, a}, {:ok, b}} when is_map(a) and is_map(b) -> changes(a, b, path)
        _ -> [{:changed, path}]
      end
    end)
  end

  defp route(result, event, %{source: source, rules: rules} = config) do
    path = Sources.get_directive_path(source, Sources.only_default_backends_directive())
    only_default? = Sources.directive_set?(path, event)
    matches = RulesTree.matching_rule_ids(event, RulesTree.build(rules)) |> Enum.sort()
    by_id = Map.new(rules, &{&1.id, &1})

    defaults = if source.default_ingest_backend_enabled?, do: config.default_ids, else: []

    direct =
      Enum.map(defaults, &{:account_default, &1}) ++
        Enum.map(config.attached_ids, &{:attached, &1})

    direct_paths =
      direct
      |> Enum.uniq_by(&elem(&1, 1))
      |> Enum.map(fn {via, id} -> backend(via, id, config, only_default?) end)

    routed =
      Enum.map(matches, fn id ->
        case Map.fetch!(by_id, id) do
          %Rule{backend_id: backend_id} when not is_nil(backend_id) ->
            case backend({:rule, id}, backend_id, config, only_default?) do
              {via, target, :selected} ->
                # Routing back into the same source runs its drop filter again.
                if drop?(event, source),
                  do: {via, target, :drop_lql},
                  else: {via, target, :selected}

              other ->
                other
            end

          %Rule{sink: sink} ->
            {{:rule, id}, {:source, sink}, :unknown}
        end
      end)

    system =
      case config.system do
        nil ->
          {:system, :legacy, :selected}

        :unknown ->
          {:system, nil, :unknown}

        %Backend{id: id, enabled: enabled} ->
          {:system, id, if(enabled, do: :selected, else: :disabled)}
      end

    %{result | matching_rules: matches, paths: [system | direct_paths ++ routed]}
  end

  defp backend(via, id, config, only_default?) do
    decision =
      case Map.get(config.backends, id) do
        nil -> :unknown
        %Backend{enabled: false} -> :disabled
        %Backend{default_ingest?: false} when only_default? -> :only_default
        %Backend{} -> :selected
      end

    {via, id, decision}
  end
end
