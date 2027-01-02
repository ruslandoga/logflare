defmodule LogflareWeb.Source.SearchLV.TailTimersTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Logflare.Logs.SearchOperation
  alias Logflare.Logs.SearchQueryExecutor
  alias Logflare.Lql.Rules
  alias LogflareWeb.Source.SearchLV

  setup :verify_on_exit!

  test "a new chart result replaces the previous timer" do
    result = {:search_result, %{aggregates: struct(SearchOperation, rows: [])}}
    {:noreply, first} = SearchLV.handle_info(result, socket())
    {:noreply, second} = SearchLV.handle_info(result, first)

    refute Process.read_timer(first.assigns.chart_timer)
    assert Process.read_timer(second.assigns.chart_timer)
  end

  test "pause cancels both queries and ignores ticks already in the mailbox after resume" do
    events = :erlang.start_timer(60_000, self(), :tailing_timer)
    chart = :erlang.start_timer(60_000, self(), :chart_timer)
    active = Phoenix.Component.assign(socket(), tailing_timer: events, chart_timer: chart)

    expect(SearchQueryExecutor, :cancel_query, fn _ -> :ok end)
    expect(SearchQueryExecutor, :cancel_agg, fn _ -> :ok end)
    {:noreply, paused} = SearchLV.handle_info(:soft_pause, active)
    refute Process.read_timer(events)
    refute Process.read_timer(chart)

    refute paused.assigns.loading
    refute paused.assigns.chart_loading
    expect(SearchQueryExecutor, :query, fn _, _ -> :ok end)
    expect(SearchQueryExecutor, :query_agg, fn _, _ -> :ok end)
    {:noreply, resumed} = SearchLV.handle_event("soft_play", %{}, paused)
    assert resumed.assigns.tailing?

    assert {:noreply, ^resumed} =
             SearchLV.handle_info({:timeout, events, :tailing_timer}, resumed)

    assert {:noreply, ^resumed} = SearchLV.handle_info({:timeout, chart, :chart_timer}, resumed)
  end

  test "only a current tick runs its query and it can run only once" do
    for {key, query} <- [tailing_timer: :query, chart_timer: :query_agg] do
      timer = make_ref()
      current = Phoenix.Component.assign(socket(), key, timer)
      expect(SearchQueryExecutor, query, fn _, _ -> :ok end)
      {:noreply, done} = SearchLV.handle_info({:timeout, timer, key}, current)
      assert is_nil(done.assigns[key])
      assert {:noreply, ^done} = SearchLV.handle_info({:timeout, timer, key}, done)
    end
  end

  defp socket do
    %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        source: %{token: :sample},
        uri_params: %{},
        loading: true,
        chart_loading: true,
        tailing?: true,
        tailing_timer: nil,
        chart_timer: nil,
        lql_rules: [Rules.default_chart_rule()],
        executor_pid: self()
      }
    }
  end
end
