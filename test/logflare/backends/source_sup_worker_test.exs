defmodule Logflare.Backends.SourceSupWorkerTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Logflare.Backends
  alias Logflare.Backends.SourceSup
  alias Logflare.Backends.SourceSupWorker
  alias Logflare.Rules
  alias Logflare.Sources

  setup :verify_on_exit!

  test "waits for the next check when the source lookup is unavailable" do
    expect(Sources.Cache, :get_by_id, fn 1 -> {:error, :database_unavailable} end)
    state = %{source_id: 1, interval: 1}
    assert {:noreply, ^state} = SourceSupWorker.handle_info(:check, state)
    assert_receive :check
  end

  test "starts each missing destination once, preferring direct links over rules" do
    source = %Sources.Source{id: 1}
    backend = %Backends.Backend{id: 2}
    existing = %{id: {__MODULE__, 1, 3}, start: {Agent, :start_link, [fn -> :ok end]}}
    {:ok, supervisor} = Supervisor.start_link([existing], strategy: :one_for_one)
    rules = for id <- [2, 3, 4, 4], do: %Rules.Rule{source_id: 1, backend_id: id}

    expect(Sources.Cache, :get_by_id, fn 1 -> source end)
    expect(Backends, :via_source, fn ^source, SourceSup -> supervisor end)
    expect(Backends, :list_backends, fn [source_id: 1] -> [backend] end)
    expect(Rules, :list_rules_with_backend, fn ^source -> rules end)
    expect(SourceSup, :start_backend_child, fn ^source, ^backend -> :ok end)
    expect(SourceSup, :start_rule_child, fn %{backend_id: 4} -> :ok end)

    state = %{source_id: 1, interval: 60_000}
    assert {:noreply, ^state} = SourceSupWorker.handle_info(:check, state)
    Supervisor.stop(supervisor)
  end
end
