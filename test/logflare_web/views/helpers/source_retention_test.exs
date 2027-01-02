defmodule LogflareWeb.Helpers.SourceRetentionTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Logflare.Backends
  alias Logflare.Google.BigQuery
  alias Logflare.Sources.Source
  alias LogflareWeb.Helpers.SourceRetention

  setup :verify_on_exit!

  @source %Source{token: :demo, user_id: 123, retention_days: 3}
  @check %{"check_retention" => "true"}

  test "distinguishes saved days, inherited days and an unavailable setting" do
    reject(&BigQuery.get_table/1)

    assert SourceRetention.setting(%{@source | bigquery_table_ttl: 1}) ==
             "BigQuery retention · 1 day (saved)"

    assert SourceRetention.setting(@source) == "BigQuery retention · 3 days (default)"
    assert SourceRetention.setting(%Source{}) == "BigQuery retention unknown"
  end

  test "only explicit checks on a default BigQuery backend can read a table" do
    reject(&BigQuery.get_table/1)
    assert SourceRetention.check(@source, %{}) == nil
    assert SourceRetention.check(@source, %{"check_retention" => "false"}) == nil
    stub(Backends, :bigquery_default_backend?, fn -> false end)
    assert SourceRetention.check(@source, @check) == nil
  end

  test "reads only the assigned source and reports the actual expiration without rounding" do
    stub(Backends, :bigquery_default_backend?, fn -> true end)

    for {ms, label} <- [{"604800000", "7 days"}, {86_400_000, "1 day"}, {1_080_000, "1080000 ms"}] do
      expect(BigQuery, :get_table, fn @source ->
        {:ok, %{timePartitioning: %{expirationMs: ms}}}
      end)

      params = Map.merge(@check, %{"source_id" => "other", "project_id" => "other"})

      assert SourceRetention.check(@source, params) ==
               "BigQuery reports a partition expiration of #{label}."
    end
  end

  test "distinguishes no expiration, no partitioning and an unavailable response" do
    stub(Backends, :bigquery_default_backend?, fn -> true end)

    expect(BigQuery, :get_table, fn @source ->
      {:ok, %{timePartitioning: %{expirationMs: nil}}}
    end)

    assert SourceRetention.check(@source, @check) == "BigQuery reports no partition expiration."

    expect(BigQuery, :get_table, fn @source -> {:ok, %{timePartitioning: nil}} end)
    assert SourceRetention.check(@source, @check) == "BigQuery reports no time partitioning."

    for response <- [
          {:error, :unavailable},
          {:ok, %{timePartitioning: %{expirationMs: "7 days"}}}
        ] do
      expect(BigQuery, :get_table, fn @source -> response end)

      assert SourceRetention.check(@source, @check) ==
               "Could not read the BigQuery partition expiration. Try again."
    end
  end
end
