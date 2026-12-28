defmodule Logflare.Backends.Adaptor.ClickHouseAdaptor.ReadAttemptTest do
  use ExUnit.Case
  alias Logflare.Backends.Adaptor.ClickHouseAdaptor
  alias ClickHouseAdaptor.{ReadAttempt, ReadClusterOverrides}
  alias Logflare.Backends.{Backend, QueryError}
  alias Logflare.Endpoints.{EndpointQuery, ResultsCache}

  test "Preview uses the execution limit and settings" do
    endpoint = struct(EndpointQuery, max_limit: 10)
    backend = struct(Backend, config: %{}, type: :clickhouse)

    opts = [
      query_type: :endpoint,
      allow_clickhouse_sql_settings: true,
      read_cluster: "quarantine"
    ]

    sql = "SELECT 1 LIMIT 50"
    assert {:ok, preview} = ClickHouseAdaptor.preview_endpoint_query(backend, sql, endpoint, opts)
    assert preview =~ "LIMIT least(50, 10)"
    assert preview =~ "priority = 20"
    assert {:ok, limited} = Logflare.Sql.DialectTransformer.ClickHouse.apply_limit(sql, 10, opts)
    assert {:ok, ^preview} = ClickHouseAdaptor.prepare_query(backend, limited, opts)
  end

  test "A truncated response runs once and a warm cache keeps its original expiry" do
    transport = %Mint.TransportError{reason: :closed}

    query = fn _pool ->
      send(self(), :posted)
      {:error, transport}
    end

    assert {:error, ^transport} = ReadAttempt.run(fn -> {:ok, :pool} end, query)
    assert_received :posted
    refute_received :posted

    error = %QueryError{kind: :connection_error, backend: ClickHouseAdaptor, raw_error: transport}

    endpoint =
      struct(EndpointQuery, cache_duration_seconds: 120, proactive_requerying_seconds: 10)

    expiry = Process.send_after(self(), :shutdown, 120_000)
    state = %ResultsCache{cached_result: %{rows: [1]}, shutdown_timer: expiry}
    message = {make_ref(), {:error, error, endpoint}}
    assert {:noreply, fresh} = ResultsCache.handle_info(message, state)
    assert fresh.cached_result == state.cached_result
    assert fresh.shutdown_timer == expiry
    assert is_reference(fresh.refresh_timer)
    Process.cancel_timer(fresh.refresh_timer)
    Process.cancel_timer(expiry)

    ref = make_ref()

    assert {:stop, :normal, _} =
             ResultsCache.handle_info(message, %ResultsCache{waiting_callers: [{self(), ref}]})

    assert_received {^ref, {:error, ^error}}
  end

  test "Checkout exits and HTTP pre-send closure consume a shared retry" do
    closed = %Mint.HTTPError{module: Mint.HTTP1, reason: :closed}

    query = fn _ ->
      send(self(), :attempt)

      if Process.put(:started, true),
        do: {:error, closed},
        else: exit({:noproc, {DBConnection.Holder, :checkout, []}})
    end

    assert {:pre_send_error, ^closed} = ReadAttempt.run(fn -> {:ok, :pool} end, query)
    assert_received :attempt
    assert_received :attempt
    refute_received :attempt

    for cause <- [:shutdown, {:shutdown, :deleting}, :backend_not_found],
        do: refute(ReadAttempt.allow_failover?(cause))
  end

  test "Requested label, quarantine policy, fallback pool and cache redaction stay independent" do
    rules = [%{"match" => %{"label" => "general"}, "read_cluster" => "quarantine"}]

    config = %{
      read_cluster_overrides: rules,
      read_only_urls: %{"general" => "local"},
      default_read_cluster: "general"
    }

    backend = struct(Backend, config: config, id: 1, type: :clickhouse)
    query = struct(EndpointQuery, id: 5)
    route = ReadClusterOverrides.resolve(backend, query, "general")
    opts = ReadClusterOverrides.options([], route)
    assert opts[:requested_read_cluster] == "general"
    assert opts[:read_cluster] == "quarantine"
    assert opts[:read_cluster_rule] == 1

    assert ClickHouseAdaptor.resolve_read_cluster_label(backend, route.effective_label) ==
             "general"

    assert ReadClusterOverrides.cache_route(route, true) == {:routed, {1, "quarantine", true}}

    assert ReadClusterOverrides.cache_route(route, false) !=
             ReadClusterOverrides.cache_route(route, true)

    next = ReadClusterOverrides.resolve(%{backend | config: %{}}, query, "general")
    assert ReadClusterOverrides.cache_route(next, true) == :legacy
  end
end
