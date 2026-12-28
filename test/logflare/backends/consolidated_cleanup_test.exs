defmodule Logflare.Backends.ConsolidatedCleanupTest do
  use ExUnit.Case, async: false
  use Mimic

  alias Logflare.Backends
  alias Logflare.Backends.ConsolidatedSup
  alias Logflare.Backends.ConsolidatedSupWorker
  alias Logflare.SingleTenant

  setup :verify_on_exit!

  test "cleanup stops only the pipeline it saw at the start of the check" do
    # Other tests can leave pipelines on this shared supervisor. Include
    # them in the desired set so cleanup only visits our own child.
    existing =
      for {id, _} <- ConsolidatedSup.list_pipelines(),
          do: %Backends.Backend{id: id, type: :clickhouse}

    id = Enum.max([0 | Enum.map(existing, & &1.id)]) + 1
    supervisor = ConsolidatedSup.DynamicSupervisor
    name = Backends.via_backend(id, __MODULE__)
    child = %{id: id, start: {Agent, :start_link, [fn -> :ok end, [name: name]]}}
    {:ok, old} = DynamicSupervisor.start_child(supervisor, child)

    on_exit(fn ->
      ConsolidatedSup.stop_pipeline(id)
      :persistent_term.erase({ConsolidatedSupWorker, :ready?})
    end)

    stub(Backends, :list_backends, fn _ -> existing end)
    stub(Backends.Adaptor, :consolidated_ingest?, fn _ -> true end)
    stub(SingleTenant, :get_default_clickhouse_backend, fn -> nil end)

    expect(Backends.Cache, :get_backend, fn ^id ->
      :ok = DynamicSupervisor.terminate_child(supervisor, old)
      {:ok, replacement} = DynamicSupervisor.start_child(supervisor, child)
      send(self(), {:started, replacement})
      nil
    end)

    {:ok, state, _} = ConsolidatedSupWorker.init(interval: 60_000)
    ConsolidatedSupWorker.handle_info(:check, state)
    assert_received {:started, replacement}
    assert Process.alive?(replacement)

    expect(Backends.Cache, :get_backend, fn ^id -> nil end)
    ConsolidatedSupWorker.handle_info(:check, state)
    refute Process.alive?(replacement)
  end
end
