defmodule NotificationClock do
  @moduledoc """
  One timer per source. A shared task supervisor runs deliveries independently.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    read = Keyword.fetch!(opts, :read)
    interval = Keyword.fetch!(opts, :interval)
    targets = Keyword.fetch!(opts, :targets)
    initial = read.()
    Process.send_after(self(), :tick, interval)

    {:ok,
     %{
       read: read,
       interval: interval,
       targets: targets,
       supervisor: Keyword.fetch!(opts, :supervisor),
       completed: Map.new(targets, fn {name, _send} -> {name, initial} end),
       running: %{}
     }}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.interval)
    sample = state.read.()

    running =
      Enum.reduce(state.targets, state.running, fn {name, deliver}, running ->
        count = delta(sample, Map.fetch!(state.completed, name))

        if count > 0 and not Enum.any?(running, fn {_ref, {target, _}} -> target == name end) do
          task = Task.Supervisor.async_nolink(state.supervisor, fn -> deliver.(count) end)
          Map.put(running, task.ref, {name, sample})
        else
          running
        end
      end)

    {:noreply, %{state | running: running}}
  end

  def handle_info({ref, result}, state) when is_map_key(state.running, ref) do
    Process.demonitor(ref, [:flush])
    {{name, sample}, running} = Map.pop!(state.running, ref)

    completed =
      if result == :ok, do: Map.put(state.completed, name, sample), else: state.completed

    {:noreply, %{state | running: running, completed: completed}}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply, %{state | running: Map.delete(state.running, ref)}}
  end

  defp delta({generation, total}, {generation, last}), do: total - last
  defp delta({_generation, total}, _previous), do: total
end
