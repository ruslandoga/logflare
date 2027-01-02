defmodule Logflare.Backends.SourceSupWorker do
  @moduledoc """
  Worker that performs periodic cleanup ensure that SourceSup procs are correctly pulled down when deleted.
  """
  use GenServer
  alias Logflare.Sources
  alias Logflare.Backends
  alias Logflare.Rules
  alias Logflare.Backends.SourceSup

  @default_interval :timer.minutes(10)

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  def init(opts) do
    source = opts[:source]
    state = %{source_id: source.id, interval: Keyword.get(opts, :interval, @default_interval)}
    Process.send_after(self(), :check, state.interval)
    {:ok, state}
  end

  def handle_info(:check, state) do
    source = Sources.Cache.get_by_id(state.source_id)
    do_check(source)
    Process.send_after(self(), :check, state.interval)
    {:noreply, state}
  end

  defp do_check(nil), do: :noop
  defp do_check({:error, :database_unavailable}), do: :noop

  defp do_check(source) do
    backends = Backends.list_backends(source_id: source.id)
    attached = MapSet.new(backends, & &1.id)
    rules = Map.new(Rules.list_rules_with_backend(source), &{&1.backend_id, &1})
    via = Backends.via_source(source, SourceSup)

    running =
      for {{_mod, _source_id, id}, _, _, _} <- Supervisor.which_children(via),
          not is_nil(id),
          into: MapSet.new(),
          do: id

    for backend <- backends, backend.id not in running do
      SourceSup.start_backend_child(source, backend)
    end

    for {id, rule} <- rules, id not in running, id not in attached do
      SourceSup.start_rule_child(rule)
    end

    for id <- running, id not in attached, not Map.has_key?(rules, id) do
      SourceSup.stop_backend_child(source, id)
    end
  end
end
