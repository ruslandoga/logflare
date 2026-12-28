defmodule Logflare.Lql.Sandboxed do
  @moduledoc """
  Sandboxed LQL query functions.
  """

  import Ecto.Query
  import Logflare.Utils.Guards

  alias Logflare.Backends.Adaptor.BigQueryAdaptor
  alias Logflare.Backends.Adaptor.ClickHouseAdaptor
  alias Logflare.Backends.Adaptor.PostgresAdaptor
  alias Logflare.Lql.BackendTransformer
  alias Logflare.Lql.Parser
  alias Logflare.Lql.Rules
  alias Logflare.Lql.Rules.ChartRule
  alias Logflare.Lql.Rules.FilterRule
  alias Logflare.Lql.Rules.FromRule
  alias Logflare.Lql.Rules.SelectRule

  @typep dialect :: :bigquery | :clickhouse | :postgres

  @doc """
  Converts an LQL query string to a SQL query string for use in sandboxed endpoints.

  If the LQL string contains a `FromRule` (e.g., `f:table_name`), that table name
  will be used instead of the `cte_table_name` parameter.
  """
  @spec to_sandboxed_sql(
          lql_string :: String.t(),
          cte_table_name :: String.t(),
          dialect :: dialect()
        ) :: {:ok, String.t()} | {:error, term()}
  def to_sandboxed_sql(lql_string, cte_table_name, dialect)
      when is_binary(lql_string) and is_non_empty_binary(cte_table_name) and
             dialect in [:bigquery, :clickhouse, :postgres] do
    with {:ok, rules} <- Parser.parse(lql_string) do
      from_rules(rules, cte_table_name, dialect)
    end
  end

  @doc false
  def from_rules(lql_rules, cte_table_name, dialect) do
    if length(Rules.get_chart_rules(lql_rules)) <= 1 do
      # Determine table name: use FromRule if present, otherwise use cte_table_name parameter
      table_name =
        case Rules.get_from_rule(lql_rules) do
          %FromRule{table: table} -> table
          nil -> cte_table_name
        end

      filter_rules = Rules.get_filter_rules(lql_rules)
      chart_rule = Rules.get_chart_rule(lql_rules)

      query =
        if chart_rule do
          build_chart_query(table_name, chart_rule, filter_rules, dialect)
        else
          select_rules = Rules.get_select_rules(lql_rules)

          build_select_query(table_name, select_rules, filter_rules, dialect)
        end

      ecto_query_to_sql_string(query, dialect)
    else
      {:error, "Sandboxed SQL supports at most one chart rule"}
    end
  end

  @spec build_select_query(
          cte_table_name :: String.t(),
          select_rules :: [SelectRule.t()],
          filter_rules :: [FilterRule.t()],
          dialect :: dialect()
        ) :: Ecto.Query.t()
  defp build_select_query(cte_table_name, select_rules, filter_rules, dialect) do
    # Wildcards keep the existing inference policy.
    projections =
      cond do
        select_rules != [] and not Rules.has_wildcard_selection?(select_rules) ->
          select_rules

        filter_rules == [] ->
          [%SelectRule{path: "timestamp"}]

        true ->
          for rule <- Enum.uniq_by(filter_rules, & &1.path), do: %SelectRule{path: rule.path}
      end

    query = from(t in cte_table_name, select: %{})

    if dialect == :bigquery do
      BackendTransformer.BigQuery.project_filtered(query, projections, filter_rules)
    else
      query
      |> Logflare.Lql.apply_filter_rules(filter_rules, dialect: dialect)
      |> Logflare.Lql.apply_select_rules(projections, dialect: dialect)
    end
  end

  @spec build_chart_query(
          cte_table_name :: String.t(),
          chart_rule :: ChartRule.t(),
          filter_rules :: [FilterRule.t()],
          dialect :: dialect()
        ) :: Ecto.Query.t()
  defp build_chart_query(
         cte_table_name,
         %ChartRule{aggregate: aggregate, path: path, period: period},
         filter_rules,
         dialect
       ) do
    query =
      from(t in cte_table_name)
      |> Logflare.Lql.apply_filter_rules(filter_rules, dialect: dialect)

    transformer = BackendTransformer.for_dialect(dialect)
    transformer.transform_chart_rule(query, aggregate, path, period, "timestamp")
  end

  @spec ecto_query_to_sql_string(query :: Ecto.Query.t(), dialect :: dialect()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp ecto_query_to_sql_string(query, dialect) do
    adaptor =
      case dialect do
        :bigquery -> BigQueryAdaptor
        :clickhouse -> ClickHouseAdaptor
        :postgres -> PostgresAdaptor
      end

    with {:ok, {sql, _params}} <- adaptor.ecto_to_sql(query, inline_params: true) do
      {:ok, sql}
    end
  end
end
