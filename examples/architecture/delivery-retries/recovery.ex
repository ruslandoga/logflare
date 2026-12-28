defmodule DeliveryExample.Recovery do
  @moduledoc """
  Checks failed spool resources off the ingest path. Callbacks must exercise
  their own resource without submitting a customer's event as a probe.
  """
  use GenServer
  alias Logflare.Backends.Spool.Health

  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))
  def route(:mem), do: if(Health.healthy?(:upload), do: :spool, else: :direct)
  def route(:wal), do: if(Health.healthy?(:disk), do: route(:mem), else: :direct)

  def init(state) do
    send(self(), :check)
    {:ok, state}
  end

  def handle_info(:check, state) do
    state.probes
    |> Enum.reject(fn {scope, _} -> Health.healthy?(scope) end)
    |> Task.async_stream(fn {scope, probe} -> {scope, probe.()} end,
      timeout: state.timeout,
      on_timeout: :kill_task
    )
    |> Enum.each(fn
      {:ok, {scope, :ok}} -> Health.report_recovery!(scope)
      _ -> :ok
    end)

    Process.send_after(self(), :check, state.interval)
    {:noreply, state}
  end
end
