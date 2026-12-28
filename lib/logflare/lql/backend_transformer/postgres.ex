defmodule Logflare.Lql.BackendTransformer.Postgres do
  @moduledoc """
  PostgreSQL-specific LQL backend transformer implementation.

  This module implements the `Logflare.Lql.BackendTransformer` behaviour for PostgreSQL,
  providing translation of LQL rules into PostgreSQL-compatible Ecto queries with proper
  JSONB path operations for nested field access.
  """

  @behaviour Logflare.Lql.BackendTransformer

  import Ecto.Query

  alias Ecto.Query
  alias Logflare.Lql.Rules.ChartRule

  @special_top_level ~w(event_message timestamp id)

  # PostgreSQL-specific macros for time truncation
  defmacrop pg_trunc_second(ts_field) do
    quote do: fragment("date_trunc('second', ?)", unquote(ts_field))
  end

  defmacrop pg_trunc_minute(ts_field) do
    quote do: fragment("date_trunc('minute', ?)", unquote(ts_field))
  end

  defmacrop pg_trunc_hour(ts_field) do
    quote do: fragment("date_trunc('hour', ?)", unquote(ts_field))
  end

  defmacrop pg_trunc_day(ts_field) do
    quote do: fragment("date_trunc('day', ?)", unquote(ts_field))
  end

  @impl true
  def dialect, do: "postgres"

  @impl true
  def quote_style, do: "\""

  @impl true
  def validate_transformation_data(%{schema: _}), do: :ok

  def validate_transformation_data(_data) do
    {:error, "Postgres transformer requires schema in transformation data"}
  end

  @impl true
  def build_transformation_data(base_data), do: base_data

  @impl true
  def apply_select_rules_to_query(query, select_rules, _opts \\ [])
  def apply_select_rules_to_query(query, [], _opts), do: query

  def apply_select_rules_to_query(query, select_rules, _opts) do
    if Enum.any?(select_rules, & &1.wildcard) do
      query
    else
      build_combined_select(query, select_rules)
    end
  end

  @impl true
  def apply_filter_rules_to_query(query, filter_rules, opts \\ [])
  def apply_filter_rules_to_query(query, [], _opts), do: query

  def apply_filter_rules_to_query(query, rules, _opts) do
    Enum.reduce(rules, query, fn rule, acc_query ->
      where_match_filter_rule(acc_query, rule)
    end)
  end

  @impl true
  def handle_nested_field_access(query, _field_path) do
    # PostgreSQL handles nested fields via JSONB operators without joins
    query
  end

  @impl true
  def transform_filter_rule(rule, _transformation_data) do
    value = if rule.operator in [:range, :level_range], do: rule.values, else: rule.value
    dynamic_where_filter_rule(rule.path, rule.operator, value, rule.modifiers)
  end

  @doc """
  Transforms a `ChartRule` into a PostgreSQL chart query with time-series aggregation.

  This function creates an Ecto query with appropriate GROUP BY, aggregation,
  and time truncation for the specified period and aggregate function.
  """
  @impl true
  @spec transform_chart_rule(
          query :: Ecto.Query.t(),
          aggregate :: atom(),
          field_path :: String.t(),
          period :: :second | :minute | :hour | :day,
          timestamp_field :: String.t()
        ) :: Ecto.Query.t()
  def transform_chart_rule(query, aggregate, field_path, period, timestamp_field) do
    rule = %ChartRule{aggregate: aggregate, path: field_path, period: period}
    transform_chart_rules(query, [{rule, :count}], timestamp_field)
  end

  @spec transform_chart_rules(Query.t(), [{ChartRule.t(), atom() | String.t()}], String.t()) ::
          Query.t()
  def transform_chart_rules(query, [{%ChartRule{period: period}, _} | _] = rules, timestamp_field) do
    timestamp =
      case period do
        :second -> dynamic([t], pg_trunc_second(field(t, ^timestamp_field)))
        :minute -> dynamic([t], pg_trunc_minute(field(t, ^timestamp_field)))
        :hour -> dynamic([t], pg_trunc_hour(field(t, ^timestamp_field)))
        :day -> dynamic([t], pg_trunc_day(field(t, ^timestamp_field)))
      end

    values =
      Map.new(rules, fn {%ChartRule{aggregate: aggregate, path: path}, key} ->
        field =
          case build_jsonb_path_expression(
                 if(aggregate == :count, do: timestamp_field, else: path)
               ) do
            {:top_level, column} -> dynamic([t], field(t, ^column))
            {:jsonb, expr} when aggregate == :countd -> expr
            {:jsonb, expr} -> dynamic(fragment("(?)::double precision", ^expr))
          end

        {key, aggregate_value(aggregate, field)}
      end)

    query
    |> select(^Map.put(values, :timestamp, timestamp))
    |> group_by(^timestamp)
    |> order_by(^timestamp)
  end

  @spec aggregate_value(atom(), Ecto.Query.dynamic_expr()) :: Ecto.Query.dynamic_expr()
  defp aggregate_value(aggregate, field) do
    case aggregate do
      :sum ->
        dynamic(sum(^field))

      :avg ->
        dynamic(avg(^field))

      :count ->
        dynamic(count(^field))

      :countd ->
        dynamic(count(^field, :distinct))

      :max ->
        dynamic(max(^field))

      percentile ->
        value = ChartRule.percentile_to_value(percentile)
        dynamic(fragment("percentile_cont(?) WITHIN GROUP (ORDER BY ?)", ^value, ^field))
    end
  end

  @impl true
  def transform_select_rule(%{wildcard: true}, _transformation_data) do
    {:wildcard, []}
  end

  def transform_select_rule(%{path: path} = _select_rule, _transformation_data)
      when is_binary(path) do
    if path in @special_top_level or not String.contains?(path, ".") do
      {:field, path, []}
    else
      {:nested_field, path, []}
    end
  end

  def transform_select_rule(select_rule, _transformation_data) do
    {:error, "Invalid SelectRule: #{inspect(select_rule)}"}
  end

  @doc """
  Query filter where `timestamp` is older than a given interval.

  `unit` must be one of `MICROSECOND`, `MILLISECOND`, `SECOND`, `MINUTE`, `HOUR`, or `DAY`.
  """
  @spec where_timestamp_ago(Query.t(), DateTime.t(), count :: integer(), unit :: String.t()) ::
          Query.t()
  def where_timestamp_ago(query, datetime, count, unit) do
    case unit do
      "MICROSECOND" ->
        query
        |> where(
          [t],
          t.timestamp >= fragment("? - INTERVAL '? microseconds'", ^datetime, ^count)
        )

      "MILLISECOND" ->
        query
        |> where(
          [t],
          t.timestamp >= fragment("? - INTERVAL '? milliseconds'", ^datetime, ^count)
        )

      "SECOND" ->
        query
        |> where(
          [t],
          t.timestamp >= fragment("? - INTERVAL '? seconds'", ^datetime, ^count)
        )

      "MINUTE" ->
        query
        |> where(
          [t],
          t.timestamp >= fragment("? - INTERVAL '? minutes'", ^datetime, ^count)
        )

      "HOUR" ->
        query
        |> where(
          [t],
          t.timestamp >= fragment("? - INTERVAL '? hours'", ^datetime, ^count)
        )

      "DAY" ->
        query
        |> where(
          [t],
          t.timestamp >= fragment("? - INTERVAL '? days'", ^datetime, ^count)
        )

      _ ->
        raise ArgumentError, "Invalid interval: #{unit}"
    end
  end

  @spec where_match_filter_rule(
          query :: Query.t(),
          rule :: map()
        ) :: Query.t()
  defp where_match_filter_rule(query, rule) do
    where(query, ^transform_filter_rule(rule, %{}))
  end

  @spec dynamic_where_filter_rule(
          field_path :: String.t(),
          operator :: atom(),
          value :: any(),
          modifiers :: map()
        ) :: Query.dynamic_expr()
  defp dynamic_where_filter_rule(field_path, operator, value, modifiers) do
    clause =
      case build_jsonb_path_expression(field_path, operator) do
        {:top_level, field} ->
          build_operator_clause_top_level(field, operator, value)

        {:jsonb, path_expr} ->
          build_operator_clause_jsonb(path_expr, operator, value)
      end

    apply_negation_if_needed(clause, field_path, operator, value, modifiers)
  end

  @spec apply_negation_if_needed(
          Query.dynamic_expr(),
          String.t(),
          atom(),
          any(),
          map()
        ) :: Query.dynamic_expr()
  defp apply_negation_if_needed(clause, _field_path, :=, :NULL, %{negate: true}) do
    dynamic([l], not (^clause))
  end

  defp apply_negation_if_needed(clause, field_path, _operator, _value, %{negate: true}) do
    case build_jsonb_path_expression(field_path) do
      {:top_level, field} ->
        dynamic([l], fragment("? IS NULL", field(l, ^field)) or not (^clause))

      {:jsonb, _path_expr} ->
        dynamic([l], not (^clause))
    end
  end

  defp apply_negation_if_needed(clause, _field_path, _operator, _value, _modifiers) do
    clause
  end

  @spec build_operator_clause_top_level(String.t(), atom(), any()) :: Query.dynamic_expr()
  defp build_operator_clause_top_level(field, operator, value) do
    case operator do
      :range ->
        [left, right] = value
        dynamic([l], fragment("? BETWEEN ? AND ?", field(l, ^field), ^left, ^right))

      :level_range ->
        Logflare.Lql.BackendTransformer.any_level(dynamic([l], field(l, ^field)), value)

      :> ->
        dynamic([l], field(l, ^field) > ^value)

      :>= ->
        dynamic([l], field(l, ^field) >= ^value)

      :< ->
        dynamic([l], field(l, ^field) < ^value)

      :<= ->
        dynamic([l], field(l, ^field) <= ^value)

      := ->
        case value do
          :NULL -> dynamic([l], fragment("? IS NULL", field(l, ^field)))
          _ -> dynamic([l], field(l, ^field) == ^value)
        end

      :"~" ->
        dynamic([l], fragment("? ~ ?", field(l, ^field), ^value))

      :string_contains ->
        dynamic([l], fragment("strpos(?, ?) > 0", field(l, ^field), ^value))

      :list_includes ->
        dynamic([l], fragment("? @> ?::jsonb", field(l, ^field), ^Jason.encode!([value])))

      :list_includes_regexp ->
        dynamic(
          [l],
          fragment(
            "EXISTS(SELECT 1 FROM jsonb_array_elements_text(?) AS x WHERE x ~ ?)",
            field(l, ^field),
            ^value
          )
        )
    end
  end

  @spec build_operator_clause_jsonb(Query.dynamic_expr(), atom(), any()) :: Query.dynamic_expr()
  defp build_operator_clause_jsonb(path_expr, operator, value) do
    case operator do
      :range ->
        [left, right] = value
        dynamic([l], fragment("(?)::numeric BETWEEN ? AND ?", ^path_expr, ^left, ^right))

      :level_range ->
        Logflare.Lql.BackendTransformer.any_level(path_expr, value)

      :> ->
        dynamic([l], fragment("(?)::numeric > ?", ^path_expr, ^value))

      :>= ->
        dynamic([l], fragment("(?)::numeric >= ?", ^path_expr, ^value))

      :< ->
        dynamic([l], fragment("(?)::numeric < ?", ^path_expr, ^value))

      :<= ->
        dynamic([l], fragment("(?)::numeric <= ?", ^path_expr, ^value))

      := ->
        case value do
          :NULL -> dynamic([l], fragment("? IS NULL", ^path_expr))
          _ -> dynamic([l], fragment("? = ?", ^path_expr, ^to_string(value)))
        end

      :"~" ->
        dynamic([l], fragment("? ~ ?", ^path_expr, ^value))

      :string_contains ->
        dynamic([l], fragment("strpos(?, ?) > 0", ^path_expr, ^value))

      :list_includes ->
        dynamic([l], fragment("? @> ?::jsonb", ^path_expr, ^Jason.encode!([value])))

      :list_includes_regexp ->
        dynamic(
          [l],
          fragment(
            "EXISTS(SELECT 1 FROM jsonb_array_elements_text(?) AS x WHERE x ~ ?)",
            ^path_expr,
            ^value
          )
        )
    end
  end

  defp build_jsonb_path_expression(field_path, operator \\ nil) do
    case String.split(field_path, ".") do
      [field] -> {:top_level, field}
      ["m" | rest] -> jsonb_field(["metadata" | rest], operator)
      path -> jsonb_field(path, operator)
    end
  end

  defp jsonb_field(path, operator) when operator in [:list_includes, :list_includes_regexp],
    do: {:jsonb, dynamic([l], fragment("? #> ?::text[]", l.body, ^path))}

  defp jsonb_field(path, _operator),
    do: {:jsonb, dynamic([l], fragment("? #>> ?::text[]", l.body, ^path))}

  @spec build_combined_select(Query.t(), select_rules :: [map()]) :: Query.t()
  defp build_combined_select(query, select_rules) do
    values =
      Map.new(select_rules, fn %{path: path, alias: name} ->
        field =
          case build_jsonb_path_expression(path) do
            {:top_level, column} -> dynamic([l], field(l, ^column))
            {:jsonb, expr} -> expr
          end

        if name do
          {name, dynamic(fragment("? AS ?", ^field, identifier(^name)))}
        else
          {path, field}
        end
      end)

    select_merge(query, ^values)
  end
end
