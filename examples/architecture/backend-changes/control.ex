defmodule BackendControl do
  @moduledoc """
  Per-node decision logic. Invoke from the subscriber after fetching the
  committed version. Broadcast only from the origin when a link commits.
  """

  def change(old, current, adapter) do
    changed =
      (Map.keys(old.config) ++ Map.keys(current.config))
      |> Enum.uniq()
      |> Enum.reject(&(Map.fetch(old.config, &1) == Map.fetch(current.config, &1)))

    batch = adapter.pipeline_config_keys()
    runtime = adapter.runtime_config_keys()

    cond do
      Map.take(old, [:type, :user_id, :default_ingest?, :consolidated_ingest?, :enabled]) !=
          Map.take(current, [:type, :user_id, :default_ingest?, :consolidated_ingest?, :enabled]) ->
        :replace

      changed -- (batch ++ runtime) != [] ->
        :replace

      Enum.any?(changed, &(&1 in batch)) ->
        :swap_batch

      changed != [] ->
        :refresh_runtime

      true ->
        :metadata
    end
  end

  # Use a unique token per provision attempt, even when a database name is reused.
  # Keep tokens in memory. Settings can include credentials and must not be logged.
  def provision(settings), do: %{settings: settings, token: make_ref(), ready: false}
  def acknowledge(%{token: token} = state, token, :ok), do: %{state | ready: true}
  def acknowledge(state, _, _), do: state

  def drain(%{ready: true, settings: target}, flush, write), do: flush.(&write.(target, &1))
  def drain(_, _, _), do: {:error, :provisioning}

  def committed_links(source, notify), do: notify.({:reconcile, source})

  def local_links({:reconcile, source}, load, running) do
    %{linked: linked, rules: rules} = load.(source)
    wanted = MapSet.new(linked ++ rules)

    actions =
      case running do
        :offline ->
          []

        :starting ->
          [{:reconcile_when_started, source}]

        active ->
          Enum.map(MapSet.difference(wanted, active), &{:start, &1}) ++
            Enum.map(MapSet.difference(active, wanted), &{:stop, &1})
      end

    [{:expire_links, source} | actions]
  end

  def subscriber(backend, linked, rule_sources, owners, apply_local) do
    for source <- Enum.uniq(linked), do: apply_local.({:sync, source, backend})
    for source <- Enum.uniq(rule_sources), do: apply_local.({:expire_tree, source})
    for owner <- Enum.uniq(owners), do: apply_local.({:refresh_default, owner})
    :ok
  end
end
