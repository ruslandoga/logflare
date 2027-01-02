defmodule LogflareWeb.Helpers.SourceRetention do
  @moduledoc false

  alias Logflare.Backends
  alias Logflare.Google.BigQuery
  alias Logflare.Utils.Tasks

  @day_ms :timer.hours(24)
  @unavailable "Could not read the BigQuery partition expiration. Try again."

  def setting(%{bigquery_table_ttl: ttl}) when is_integer(ttl) and ttl > 0,
    do: "BigQuery retention · #{days(ttl)} (saved)"

  def setting(%{bigquery_table_ttl: nil, retention_days: ttl}) when is_integer(ttl) and ttl > 0,
    do: "BigQuery retention · #{days(ttl)} (default)"

  def setting(_), do: "BigQuery retention unknown"

  def check(source, %{"check_retention" => "true"}) do
    if Backends.bigquery_default_backend?() do
      case Tasks.run_within(fn -> BigQuery.get_table(source) end, 3_000) do
        {:ok, {:ok, %{timePartitioning: nil}}} -> "BigQuery reports no time partitioning."
        {:ok, {:ok, %{timePartitioning: %{expirationMs: ms}}}} -> expiration(ms)
        _ -> @unavailable
      end
    end
  end

  def check(_, _), do: nil

  defp expiration(nil), do: "BigQuery reports no partition expiration."

  defp expiration(ms) when is_binary(ms) do
    case Integer.parse(ms) do
      {value, ""} -> expiration(value)
      _ -> @unavailable
    end
  end

  defp expiration(ms) when is_integer(ms) and ms > 0 do
    duration = if rem(ms, @day_ms) == 0, do: days(div(ms, @day_ms)), else: "#{ms} ms"
    "BigQuery reports a partition expiration of #{duration}."
  end

  defp expiration(_), do: @unavailable

  defp days(1), do: "1 day"
  defp days(count), do: "#{count} days"
end
